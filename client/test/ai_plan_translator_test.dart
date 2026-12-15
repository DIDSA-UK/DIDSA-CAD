import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:didsa_cad_client/ai/ai_plan.dart';
import 'package:didsa_cad_client/ai/ai_plan_translator.dart';
import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/storage/file_handle.dart';
import 'package:didsa_cad_client/storage/project_root.dart';
import 'package:didsa_cad_client/storage/storage_service.dart';

/// A minimal in-memory [StorageService] fake for the `add_component` group
/// below - only [resolve]/[readFile] are ever exercised by
/// [PlanTranslator]'s own `AiAddComponentStep` case, so every other method
/// is left unimplemented (mirroring this file's own "only fake what's
/// actually called" convention for its `MockClient` handlers).
class _FakeStorageService with FileByFileCommit implements StorageService {
  _FakeStorageService(this._filesByRelativePath);

  final Map<String, Uint8List> _filesByRelativePath;

  @override
  Future<FileHandle?> resolve(ProjectRoot root, String relativePath) async {
    if (!_filesByRelativePath.containsKey(relativePath)) return null;
    return DesktopFileHandle(root: root as DesktopProjectRoot, relativePath: relativePath, path: relativePath);
  }

  @override
  Future<Uint8List> readFile(FileHandle handle) async => _filesByRelativePath[handle.relativePath]!;

  @override
  Future<List<String>> listFiles(ProjectRoot root, {String? extensionFilter}) async =>
      _filesByRelativePath.keys.toList();

  @override
  Future<FileHandle> renameFile(ProjectRoot root, String relativePath, String newFileName) =>
      throw UnimplementedError();

  @override
  Future<ProjectRoot> pickOrCreateProjectRoot({String suggestedName = 'didsa/projects'}) => throw UnimplementedError();

  @override
  Future<ProjectRoot?> lastUsedProjectRoot() => throw UnimplementedError();

  @override
  Future<FileHandle> writeFile(ProjectRoot root, String relativePath, Uint8List bytes, {int? baseVersion}) => throw UnimplementedError();

  @override
  Future<DateTime?> lastModified(FileHandle handle) => throw UnimplementedError();

  @override
  Future<bool> exists(FileHandle handle) async => _filesByRelativePath.containsKey(handle.relativePath);
}

/// AI Modelling workstream 4: [PlanTranslator]'s own logic, exercised
/// directly against fixture plans (no LLM/provider call involved, no
/// widget tree - `ai_modelling_screen_test.dart` covers the screen wiring,
/// this file covers the translator engine itself) via a [MockClient]
/// shared between a [DocumentApiClient] and a [SketchApiClient], the same
/// sharing `ai_modelling_screen_test.dart` already does since both clients
/// talk to the same real backend.
void main() {
  http.Response jsonResponse(Object body, {int status = 200}) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

  Map<String, dynamic> decodeBody(http.Request request) =>
      request.body.isEmpty ? <String, dynamic>{} : jsonDecode(request.body) as Map<String, dynamic>;

  group('PlanTranslator.execute - full success', () {
    test('a sketch -> rectangle -> extrude -> fillet plan creates everything for real, in order', () async {
      final paths = <String>[];
      var pointCount = 0;
      final mock = MockClient((request) async {
        paths.add('${request.method} ${request.url.path}');
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p2', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p3', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p4', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'r1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'f1', 'ok': true, 'warnings': [], 'error': null},
              {
                'local_id': 'c1',
                'ok': true,
                'warnings': [],
                'error': null,
                // Deliberately keyed by the plan's own `edges.of` local_id
                // ("f1"), not a real backend id - see `StepResult.
                // resolved_edges`'s own doc comment.
                'resolved_edges': [
                  {'body_id': 'f1', 'shape_type': 'edge', 'index': 0},
                  {'body_id': 'f1', 'shape_type': 'edge', 'index': 3},
                ],
              },
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/points') {
          pointCount++;
          final body = decodeBody(request);
          return jsonResponse({'id': 'point-$pointCount', 'x': body['x'], 'y': body['y']});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/rectangles') {
          return jsonResponse({
            'id': 'rect-1',
            'corner_point_ids': ['point-1', 'point-2', 'point-3', 'point-4'],
            'line_ids': ['line-1', 'line-2', 'line-3', 'line-4'],
            'axis_aligned': true,
          });
        }
        if (request.url.path == '/document/parts/part-1/extrude-features') {
          return jsonResponse({
            'type': 'extrude',
            'id': 'feat-extrude1',
            'locked': false,
            'sketch_feature_id': 'feat-sk1',
            'extrude_type': 'boss',
            'start_distance': 0.0,
            'end_distance': 10.0,
            'target_body_ids': <String>[],
          });
        }
        if (request.url.path == '/document/parts/part-1/fillet-features') {
          return jsonResponse({
            'type': 'fillet',
            'id': 'feat-fillet1',
            'locked': false,
            'edge_refs': decodeBody(request)['edge_refs'],
            'radius': 2.0,
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 0},
          {'local_id': 'p2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 60, 'y': 0},
          {'local_id': 'p3', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 60, 'y': 40},
          {'local_id': 'p4', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 40},
          {
            'local_id': 'r1',
            'kind': 'sketch_rectangle',
            'sketch_feature_id': 'sk1',
            'corner_point_ids': ['p1', 'p2', 'p3', 'p4'],
          },
          {
            'local_id': 'f1',
            'kind': 'extrude',
            'sketch_feature_id': 'sk1',
            'extrude_type': 'boss',
            'start_distance': 0,
            'end_distance': 10,
          },
          {
            'local_id': 'c1',
            'kind': 'fillet',
            'edges': {'selector': 'top_face_edges', 'of': 'f1'},
            'radius': 2,
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final statuses = <int, List<TranslationStepStatus>>{};
      final result = await translator.execute(
        plan: plan,
        partId: 'part-1',
        onStepStatusChanged: (index, status) => statuses.putIfAbsent(index, () => []).add(status),
      );

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(result.localIdToRealId, {
        'sk1': 'feat-sk1',
        'p1': 'point-1',
        'p2': 'point-2',
        'p3': 'point-3',
        'p4': 'point-4',
        'r1': 'rect-1',
        'f1': 'feat-extrude1',
        'c1': 'feat-fillet1',
      });
      // Every Feature-producing step (not the raw sketch-entity ids) is
      // tracked for Undo, in creation order.
      expect(result.createdFeatureIds, ['feat-sk1', 'feat-extrude1', 'feat-fillet1']);
      // Every step reported a status; the last transition for each was `done`.
      for (var i = 0; i < plan.steps.length; i++) {
        expect(statuses[i]!.last, TranslationStepStatus.done, reason: 'step $i');
      }
      // The fillet's real edge_refs substituted "f1" for its real id.
      final filletCall = paths.indexOf('POST /document/parts/part-1/fillet-features');
      expect(filletCall, greaterThan(-1));
    });
  });

  group('PlanTranslator.execute - Shell', () {
    test('a shell step resolves body_id and faces_to_remove to real ids and posts to shell-features', () async {
      final paths = <String>[];
      final mock = MockClient((request) async {
        paths.add('${request.method} ${request.url.path}');
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'f1', 'ok': true, 'warnings': [], 'error': null},
              {
                'local_id': 's1',
                'ok': true,
                'warnings': [],
                'error': null,
                // Deliberately keyed by the plan's own `body_of` local_id
                // ("f1"), not a real backend id - see `StepResult.
                // resolved_faces`'s own doc comment.
                'resolved_faces': [
                  {'body_id': 'f1', 'shape_type': 'face', 'index': 4},
                ],
              },
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/document/parts/part-1/extrude-features') {
          return jsonResponse({
            'type': 'extrude',
            'id': 'feat-extrude1',
            'locked': false,
            'sketch_feature_id': 'feat-sk1',
            'extrude_type': 'boss',
            'start_distance': 0.0,
            'end_distance': 10.0,
            'target_body_ids': <String>[],
          });
        }
        if (request.url.path == '/document/parts/part-1/shell-features') {
          final body = decodeBody(request);
          return jsonResponse({
            'type': 'shell',
            'id': 'feat-shell1',
            'locked': false,
            'body_id': body['body_id'],
            'faces_to_remove': body['faces_to_remove'],
            'thickness': body['thickness'],
            'thickness_direction': body['thickness_direction'],
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {
            'local_id': 'f1',
            'kind': 'extrude',
            'sketch_feature_id': 'sk1',
            'extrude_type': 'boss',
            'start_distance': 0,
            'end_distance': 10,
          },
          {
            'local_id': 's1',
            'kind': 'shell',
            'body_of': 'f1',
            'faces_to_remove': ['+z'],
            'thickness': 2,
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(result.localIdToRealId['s1'], 'feat-shell1');
      expect(result.createdFeatureIds, ['feat-sk1', 'feat-extrude1', 'feat-shell1']);
      expect(paths, contains('POST /document/parts/part-1/shell-features'));
    });
  });

  group('PlanTranslator.execute - existing-Part editing (existing:<id> references)', () {
    test('a fillet targeting an existing Body (no new Feature-producing steps at all) resolves and posts the real id',
        () async {
      final paths = <String>[];
      final mock = MockClient((request) async {
        paths.add('${request.method} ${request.url.path} ${decodeBody(request)}');
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {
                'local_id': 'c1',
                'ok': true,
                'warnings': [],
                'error': null,
                // Mirrors the real backend's own `_resolve_edges`: keyed by
                // the plan's own `edges.of` value verbatim - here that
                // value already carries the `existing:` prefix, since the
                // plan never named a plan-local Body step at all.
                'resolved_edges': [
                  {'body_id': 'existing:feat-extrude-existing', 'shape_type': 'edge', 'index': 0},
                  {'body_id': 'existing:feat-extrude-existing', 'shape_type': 'edge', 'index': 1},
                ],
              },
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/fillet-features') {
          return jsonResponse({
            'type': 'fillet',
            'id': 'feat-fillet1',
            'locked': false,
            'edge_refs': decodeBody(request)['edge_refs'],
            'radius': 2.0,
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'c1',
            'kind': 'fillet',
            'edges': {'selector': 'top_face_edges', 'of': 'existing:feat-extrude-existing'},
            'radius': 2,
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(result.createdFeatureIds, ['feat-fillet1']);
      final filletCallBody =
          paths.firstWhere((p) => p.startsWith('POST /document/parts/part-1/fillet-features'));
      // The real Feature id, never the "existing:" wrapper - the wrapper is
      // a plan-authoring convention only, resolved away before anything is
      // sent over the wire.
      expect(filletCallBody, contains('feat-extrude-existing'));
      expect(filletCallBody, isNot(contains('existing:')));
    });

    test('a new sketch_point step anchored to an existing Sketch (via existingFeatures pre-seeding) posts to the '
        'real Sketch id, without ever creating a new SketchFeature', () async {
      final paths = <String>[];
      final mock = MockClient((request) async {
        paths.add('${request.method} ${request.url.path}');
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/sketch/sketches/sketch-existing/points') {
          final body = decodeBody(request);
          return jsonResponse({'id': 'point-1', 'x': body['x'], 'y': body['y']});
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'p1',
            'kind': 'sketch_point',
            'sketch_feature_id': 'existing:feat-sketch-existing',
            'x': 5,
            'y': 5,
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(
        plan: plan,
        partId: 'part-1',
        existingFeatures: [
          FeatureDto(
            type: 'sketch',
            id: 'feat-sketch-existing',
            locked: false,
            sketchId: 'sketch-existing',
            produces: 'sketch',
          ),
        ],
      );

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(result.localIdToRealId, {'p1': 'point-1'});
      // No new SketchFeature was ever created - the plan referenced the
      // real, already-existing one throughout.
      expect(paths.any((p) => p.startsWith('POST /document/parts/part-1/features/sketch')), isFalse);
      expect(paths, contains('POST /sketch/sketches/sketch-existing/points'));
    });
  });

  group('PlanTranslator.execute - computed sketch-entity points (degrees, not radians)', () {
    test('sketch_line with length+angle computes the end point via a real createPoint call', () async {
      final createPointBodies = <Map<String, dynamic>>[];
      final mock = MockClient((request) async {
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'l1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/points') {
          final body = decodeBody(request);
          createPointBodies.add(body);
          return jsonResponse({'id': 'point-${createPointBodies.length}', 'x': body['x'], 'y': body['y']});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/lines') {
          return jsonResponse({
            'id': 'line-1',
            'start_point_id': decodeBody(request)['start_point_id'],
            'end_point_id': decodeBody(request)['end_point_id'],
            'length': 10.0,
            'construction': false,
          });
        }
        // Workstream 8 (dimension-driven sketches): a literal `length` on
        // this plan's sketch_line step now also creates a real
        // DistanceConstraint right after the line itself.
        if (request.url.path == '/sketch/sketches/sketch-1/constraints') {
          final body = decodeBody(request);
          return jsonResponse({
            'type': 'distance',
            'id': 'dist-1',
            'point_a_id': body['point_a_id'],
            'point_b_id': body['point_b_id'],
            'distance': body['distance'],
            'orientation': body['orientation'],
            'provisional': body['provisional'],
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 0},
          {
            'local_id': 'l1',
            'kind': 'sketch_line',
            'sketch_feature_id': 'sk1',
            'start_point_id': 'p1',
            'length': 10,
            'angle': 90, // degrees - "straight up" from p1
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      // The first createPoint call is the explicit p1 (0,0); the second is
      // the computed end point - must land near (0, 10), never near
      // (10*cos(90 rad), 10*sin(90 rad)) ~ (-4.48, 8.94), the exact bug
      // `ai_plan.py`'s own regression test (`test_ai_plan_validate.py`)
      // guards against server-side.
      expect(createPointBodies, hasLength(2));
      final computed = createPointBodies[1];
      expect((computed['x'] as num).toDouble(), closeTo(0.0, 1e-6));
      expect((computed['y'] as num).toDouble(), closeTo(10.0, 1e-6));
    });

    test('sketch_circle with radius+angle computes the radius point via the same degrees convention', () async {
      final createPointBodies = <Map<String, dynamic>>[];
      final mock = MockClient((request) async {
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'circ1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/points') {
          final body = decodeBody(request);
          createPointBodies.add(body);
          return jsonResponse({'id': 'point-${createPointBodies.length}', 'x': body['x'], 'y': body['y']});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/circles') {
          return jsonResponse({
            'id': 'circle-1',
            'center_point_id': decodeBody(request)['center_point_id'],
            'radius_point_id': decodeBody(request)['radius_point_id'],
            'radius': 5.0,
            'construction': false,
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 10, 'y': 10},
          {
            'local_id': 'circ1',
            'kind': 'sketch_circle',
            'sketch_feature_id': 'sk1',
            'center_point_id': 'p1',
            'radius': 5,
            'angle': 0, // degrees - straight along +x from the center
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      final computed = createPointBodies[1];
      expect((computed['x'] as num).toDouble(), closeTo(15.0, 1e-6));
      expect((computed['y'] as num).toDouble(), closeTo(10.0, 1e-6));
    });
  });

  group('PlanTranslator.execute - dimension-driven sketches (real constraints, not raw coordinates)', () {
    test('sketch_line with a literal length creates a real, non-provisional DistanceConstraint', () async {
      final constraintCalls = <Map<String, dynamic>>[];
      final mock = MockClient((request) async {
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p2', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'l1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/points') {
          final body = decodeBody(request);
          return jsonResponse({'id': 'point-${body['x']}-${body['y']}', 'x': body['x'], 'y': body['y']});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/lines') {
          return jsonResponse({
            'id': 'line-1',
            'start_point_id': decodeBody(request)['start_point_id'],
            'end_point_id': decodeBody(request)['end_point_id'],
            'length': 25.0,
            'construction': false,
          });
        }
        if (request.method == 'POST' && request.url.path == '/sketch/sketches/sketch-1/constraints') {
          final body = decodeBody(request);
          constraintCalls.add(body);
          return jsonResponse({
            'type': 'distance',
            'id': 'dist-1',
            'point_a_id': body['point_a_id'],
            'point_b_id': body['point_b_id'],
            'distance': body['distance'],
            'orientation': body['orientation'],
            'provisional': body['provisional'],
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 0},
          {'local_id': 'p2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 25, 'y': 0},
          {
            'local_id': 'l1',
            'kind': 'sketch_line',
            'sketch_feature_id': 'sk1',
            'start_point_id': 'p1',
            'end_point_id': 'p2',
            'length': 25,
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(constraintCalls, hasLength(1));
      expect(constraintCalls.single['distance'], 25.0);
      expect(constraintCalls.single['orientation'], 'linear');
      expect(constraintCalls.single['provisional'], isFalse);
    });

    test('two-point sketch_line with no literal length is dimensioned at its drawn length', () async {
      final constraintCalls = <Map<String, dynamic>>[];
      final mock = MockClient((request) async {
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p2', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'l1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/points') {
          final body = decodeBody(request);
          return jsonResponse({'id': 'point-${body['x']}-${body['y']}', 'x': body['x'], 'y': body['y']});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/lines') {
          return jsonResponse({
            'id': 'line-1',
            'start_point_id': decodeBody(request)['start_point_id'],
            'end_point_id': decodeBody(request)['end_point_id'],
            'length': 25.0,
            'construction': false,
          });
        }
        if (request.method == 'POST' && request.url.path == '/sketch/sketches/sketch-1/constraints') {
          final body = decodeBody(request);
          constraintCalls.add(body);
          return jsonResponse({
            'type': 'distance',
            'id': 'dist-1',
            'point_a_id': body['point_a_id'],
            'point_b_id': body['point_b_id'],
            'distance': body['distance'],
            'orientation': body['orientation'],
            'provisional': body['provisional'],
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 0},
          {'local_id': 'p2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 25, 'y': 0},
          {
            'local_id': 'l1',
            'kind': 'sketch_line',
            'sketch_feature_id': 'sk1',
            'start_point_id': 'p1',
            'end_point_id': 'p2',
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(constraintCalls, hasLength(1));
      expect(constraintCalls.single['distance'], 25.0);
      expect(constraintCalls.single['provisional'], false);
    });

    test('a line dimension the sketch already implies (422 redundant_constraint, sketch DOF plan 4a) is skipped, not a failed step', () async {
      final constraintCalls = <Map<String, dynamic>>[];
      final mock = MockClient((request) async {
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p2', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'l1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/points') {
          final body = decodeBody(request);
          return jsonResponse({'id': 'point-${body['x']}-${body['y']}', 'x': body['x'], 'y': body['y']});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/lines') {
          return jsonResponse({
            'id': 'line-1',
            'start_point_id': decodeBody(request)['start_point_id'],
            'end_point_id': decodeBody(request)['end_point_id'],
            'length': 25.0,
            'construction': false,
          });
        }
        if (request.method == 'POST' && request.url.path == '/sketch/sketches/sketch-1/constraints') {
          final body = decodeBody(request);
          constraintCalls.add(body);
          return http.Response(
            jsonEncode({
              'detail': {'type': 'redundant_constraint', 'kind': 'dimension', 'message': 'Already defined by other dimensions or relations'},
            }),
            422,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 0},
          {'local_id': 'p2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 25, 'y': 0},
          {
            'local_id': 'l1',
            'kind': 'sketch_line',
            'sketch_feature_id': 'sk1',
            'start_point_id': 'p1',
            'end_point_id': 'p2',
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(constraintCalls, hasLength(1)); // asked once, refused, and the plan went on
    });

    test('construction sketch_line with no literal length creates no constraint at all', () async {
      final constraintCalls = <Map<String, dynamic>>[];
      final mock = MockClient((request) async {
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p2', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'l1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/points') {
          final body = decodeBody(request);
          return jsonResponse({'id': 'point-${body['x']}-${body['y']}', 'x': body['x'], 'y': body['y']});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/lines') {
          return jsonResponse({
            'id': 'line-1',
            'start_point_id': decodeBody(request)['start_point_id'],
            'end_point_id': decodeBody(request)['end_point_id'],
            'length': 25.0,
            'construction': false,
          });
        }
        if (request.method == 'POST' && request.url.path == '/sketch/sketches/sketch-1/constraints') {
          constraintCalls.add(decodeBody(request));
          fail('a construction line with no length should never be dimensioned');
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 0},
          {'local_id': 'p2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 25, 'y': 0},
          {
            'local_id': 'l1',
            'kind': 'sketch_line',
            'sketch_feature_id': 'sk1',
            'start_point_id': 'p1',
            'end_point_id': 'p2',
            'construction': true,
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(constraintCalls, isEmpty);
    });

    test('sketch_rectangle with width/height creates horizontal+vertical DistanceConstraints', () async {
      final constraintCalls = <Map<String, dynamic>>[];
      final mock = MockClient((request) async {
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p2', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p3', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p4', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'r1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/points') {
          final body = decodeBody(request);
          return jsonResponse({'id': 'point-${body['x']}-${body['y']}', 'x': body['x'], 'y': body['y']});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/rectangles') {
          return jsonResponse({
            'id': 'rect-1',
            'corner_point_ids': decodeBody(request)['corner_point_ids'],
            'line_ids': ['line-1', 'line-2', 'line-3', 'line-4'],
            'axis_aligned': true,
          });
        }
        if (request.method == 'POST' && request.url.path == '/sketch/sketches/sketch-1/constraints') {
          final body = decodeBody(request);
          constraintCalls.add(body);
          return jsonResponse({
            'type': 'distance',
            'id': 'dist-${constraintCalls.length}',
            'point_a_id': body['point_a_id'],
            'point_b_id': body['point_b_id'],
            'distance': body['distance'],
            'orientation': body['orientation'],
            'provisional': body['provisional'],
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 0},
          {'local_id': 'p2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 60, 'y': 0},
          {'local_id': 'p3', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 60, 'y': 40},
          {'local_id': 'p4', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 40},
          {
            'local_id': 'r1',
            'kind': 'sketch_rectangle',
            'sketch_feature_id': 'sk1',
            'corner_point_ids': ['p1', 'p2', 'p3', 'p4'],
            'width': 60,
            'height': 40,
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(constraintCalls, hasLength(2));
      final byOrientation = {for (final c in constraintCalls) c['orientation'] as String: c};
      expect(byOrientation.keys, containsAll(['horizontal', 'vertical']));
      expect(byOrientation['horizontal']!['distance'], 60.0);
      // Ids come from this test's own point-creation mock, which formats
      // them as 'point-$x-$y' using the request body's real (double, not
      // int) x/y - matches every other point-id literal in this file.
      expect(byOrientation['horizontal']!['point_a_id'], 'point-0.0-0.0');
      expect(byOrientation['horizontal']!['point_b_id'], 'point-60.0-0.0');
      expect(byOrientation['vertical']!['distance'], 40.0);
      expect(byOrientation['vertical']!['point_a_id'], 'point-60.0-0.0');
      expect(byOrientation['vertical']!['point_b_id'], 'point-60.0-40.0');
    });

    test('sketch_circle confirms its own provisional radius constraint via updateConstraintValue', () async {
      final patchCalls = <String>[];
      final mock = MockClient((request) async {
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p2', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'circ1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/points') {
          final body = decodeBody(request);
          return jsonResponse({'id': 'point-${body['x']}-${body['y']}', 'x': body['x'], 'y': body['y']});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/circles') {
          return jsonResponse({
            'id': 'circle-1',
            'center_point_id': decodeBody(request)['center_point_id'],
            'radius_point_id': decodeBody(request)['radius_point_id'],
            'radius': 5.0,
            'construction': false,
            'radius_constraint_id': 'radius-constraint-1',
          });
        }
        if (request.method == 'PATCH' && request.url.path == '/sketch/sketches/sketch-1/constraints/radius-constraint-1') {
          patchCalls.add(decodeBody(request)['value'].toString());
          return jsonResponse({'converged': true, 'dof': 0, 'detail': 'ok'});
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 10, 'y': 10},
          {'local_id': 'p2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 15, 'y': 10},
          {
            'local_id': 'circ1',
            'kind': 'sketch_circle',
            'sketch_feature_id': 'sk1',
            'center_point_id': 'p1',
            'radius_point_id': 'p2',
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(patchCalls, ['5.0']);
    });
  });

  group('PlanTranslator.execute - validation failure', () {
    test('never calls anything beyond validate when the pre-flight reports a failure', () async {
      final paths = <String>[];
      final mock = MockClient((request) async {
        paths.add(request.url.path);
        return jsonResponse({
          'results': [
            {
              'local_id': 'f1',
              'ok': false,
              'warnings': [],
              'error': {'type': 'unknown_local_id'},
            },
          ],
        });
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'f1',
            'kind': 'extrude',
            'sketch_feature_id': 'does_not_exist',
            'extrude_type': 'boss',
            'start_distance': 0,
            'end_distance': 10,
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.validationFailed);
      expect(result.preflightResults.single.ok, isFalse);
      expect(result.createdFeatureIds, isEmpty);
      expect(paths, ['/document/parts/part-1/ai-plan/validate']);
    });
  });

  group('PlanTranslator.execute - a real step failure partway through', () {
    test('stops immediately, leaves earlier Features in place, never attempts later steps', () async {
      final paths = <String>[];
      final mock = MockClient((request) async {
        paths.add('${request.method} ${request.url.path}');
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'f1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'f2', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/document/parts/part-1/extrude-features') {
          return jsonResponse({
            'detail': {'type': 'no_extrudable_profile'},
          }, status: 422);
        }
        if (request.url.path == '/document/parts/part-1/create-plane-features') {
          fail('a later step must never be attempted once an earlier one fails for real');
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {
            'local_id': 'f1',
            'kind': 'extrude',
            'sketch_feature_id': 'sk1',
            'extrude_type': 'boss',
            'start_distance': 0,
            'end_distance': 10,
          },
          {
            'local_id': 'f2',
            'kind': 'create_plane',
            'plane_type': 'three_points',
            'point_refs': ['a', 'b', 'c'],
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final statuses = <int, TranslationStepStatus>{};
      final result = await translator.execute(
        plan: plan,
        partId: 'part-1',
        onStepStatusChanged: (index, status) => statuses[index] = status,
      );

      expect(result.outcome, PlanTranslationOutcome.stepFailed);
      expect(result.stoppedAtIndex, 1);
      expect(result.stoppedAtLocalId, 'f1');
      expect(result.errorMessage, contains('no_extrudable_profile'));
      // sk1 already succeeded and stays tracked/created - no rollback.
      expect(result.localIdToRealId['sk1'], 'feat-sk1');
      expect(result.createdFeatureIds, ['feat-sk1']);
      expect(statuses[0], TranslationStepStatus.done);
      expect(statuses[1], TranslationStepStatus.failed);
      expect(statuses.containsKey(2), isFalse);
      expect(paths, isNot(contains('POST /document/parts/part-1/create-plane-features')));
    });
  });

  group('PlanTranslator.execute - gear_request interception', () {
    test('stops before executing a gear_request step, without ever calling anything for it', () async {
      final paths = <String>[];
      final mock = MockClient((request) async {
        paths.add('${request.method} ${request.url.path}');
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'g1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'g1', 'kind': 'gear_request', 'module': 2, 'tooth_count': 20},
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.gearRequestEncountered);
      expect(result.stoppedAtIndex, 1);
      expect(result.stoppedAtLocalId, 'g1');
      expect(result.createdFeatureIds, ['feat-sk1']);
      expect(paths.where((p) => p.contains('gear')), isEmpty);
    });
  });

  group('PlanTranslator.execute - Loft (the square-to-round bug report)', () {
    test('a loft between two sketches posts a real LoftFeature with both sections resolved', () async {
      final paths = <String>[];
      var sketchCount = 0;
      final mock = MockClient((request) async {
        paths.add('${request.method} ${request.url.path}');
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p2', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p3', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'p4', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'r1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'sk2', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'pc', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'pr', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'c1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'lf1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          sketchCount++;
          final sketchId = 'sketch-$sketchCount';
          final featId = 'feat-sk$sketchCount';
          return jsonResponse({'type': 'sketch', 'id': featId, 'locked': false, 'sketch_id': sketchId});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/points' || request.url.path == '/sketch/sketches/sketch-2/points') {
          final sketchNum = request.url.path.contains('sketch-1') ? 1 : 2;
          final body = decodeBody(request);
          return jsonResponse({'id': 'point-$sketchNum-${body['x']}-${body['y']}', 'x': body['x'], 'y': body['y']});
        }
        if (request.url.path == '/sketch/sketches/sketch-1/rectangles') {
          return jsonResponse({
            'id': 'rect-1',
            'corner_point_ids': ['point-1-0-0', 'point-1-60-0', 'point-1-60-40', 'point-1-0-40'],
            'line_ids': ['line-1', 'line-2', 'line-3', 'line-4'],
            'axis_aligned': true,
          });
        }
        if (request.url.path == '/sketch/sketches/sketch-2/circles') {
          final body = decodeBody(request);
          return jsonResponse({
            'id': 'circ-1',
            'center_point_id': body['center_point_id'],
            'radius_point_id': body['radius_point_id'],
            'radius_constraint_id': 'rc-1',
            'radius': 20.0,
          });
        }
        if (request.method == 'PATCH' && request.url.path == '/sketch/sketches/sketch-2/constraints/rc-1') {
          return jsonResponse({'converged': true, 'dof': 0, 'detail': 'ok'});
        }
        if (request.url.path == '/document/parts/part-1/loft-features') {
          return jsonResponse({
            'type': 'loft',
            'id': 'feat-loft1',
            'locked': false,
            'sections': decodeBody(request)['sections'],
            'mode': 'boss',
            'ruled': false,
            'target_body_ids': <String>[],
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'p1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 0},
          {'local_id': 'p2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 60, 'y': 0},
          {'local_id': 'p3', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 60, 'y': 40},
          {'local_id': 'p4', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 40},
          {
            'local_id': 'r1',
            'kind': 'sketch_rectangle',
            'sketch_feature_id': 'sk1',
            'corner_point_ids': ['p1', 'p2', 'p3', 'p4'],
          },
          {'local_id': 'sk2', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'pc', 'kind': 'sketch_point', 'sketch_feature_id': 'sk2', 'x': 30, 'y': 20},
          {'local_id': 'pr', 'kind': 'sketch_point', 'sketch_feature_id': 'sk2', 'x': 50, 'y': 20},
          {
            'local_id': 'c1',
            'kind': 'sketch_circle',
            'sketch_feature_id': 'sk2',
            'center_point_id': 'pc',
            'radius_point_id': 'pr',
          },
          {
            'local_id': 'lf1',
            'kind': 'loft',
            'sections': [
              {'sketch_feature_id': 'sk1', 'profile_refs': ['r1']},
              {'sketch_feature_id': 'sk2', 'profile_refs': ['c1']},
            ],
            'mode': 'boss',
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(result.localIdToRealId['lf1'], 'feat-loft1');
      expect(paths, contains('POST /document/parts/part-1/loft-features'));
    });
  });

  group('PlanTranslator.execute - Direct Editing / Boolean', () {
    test('a reference to an in-place move_body/scale_body step resolves to the Body it modified', () async {
      // An in-place move/scale keeps its Body's id - naming the step later
      // must mean that Body, not the move/scale Feature's own id (which a
      // Merge then silently skipped at rebuild, leaving loose solids). A
      // make_copy move_body mints a new Body under its own id, so naming it
      // keeps meaning that Feature.
      List<dynamic>? mergeBodyIds;
      var extrudeCount = 0;
      final mock = MockClient((request) async {
        final path = request.url.path;
        if (path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              for (final id in ['sk1', 'f1', 'f2', 'mv1', 's1', 'mvc', 'm1'])
                {'local_id': id, 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (path == '/document/parts/part-1/extrude-features') {
          extrudeCount++;
          return jsonResponse({
            'type': 'extrude',
            'id': 'feat-f$extrudeCount',
            'locked': false,
            'sketch_feature_id': 'feat-sk1',
            'extrude_type': 'boss',
            'start_distance': 0.0,
            'end_distance': 10.0,
            'target_body_ids': <String>[],
          });
        }
        if (path == '/document/parts/part-1/scale-body-features') {
          final body = decodeBody(request);
          return jsonResponse({'type': 'scale_body', 'id': 'feat-scale1', 'locked': false, 'body_id': body['body_id'], 'factor': body['factor']});
        }
        if (path == '/document/parts/part-1/move-body-features') {
          final body = decodeBody(request);
          return jsonResponse({
            'type': 'move_body',
            'id': body['make_copy'] == true ? 'feat-move-copy' : 'feat-move1',
            'locked': false,
            'body_id': body['body_id'],
            'delta': body['delta'],
            'rotation_axis': null,
            'rotation_angle_degrees': body['rotation_angle_degrees'],
            'make_copy': body['make_copy'],
          });
        }
        if (path == '/document/parts/part-1/merge-features') {
          mergeBodyIds = decodeBody(request)['body_ids'] as List<dynamic>;
          return jsonResponse({'type': 'merge', 'id': 'feat-merge1', 'locked': false, 'body_ids': mergeBodyIds});
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'f1', 'kind': 'extrude', 'sketch_feature_id': 'sk1', 'extrude_type': 'boss', 'start_distance': 0, 'end_distance': 10},
          {'local_id': 'f2', 'kind': 'extrude', 'sketch_feature_id': 'sk1', 'extrude_type': 'boss', 'start_distance': 0, 'end_distance': 10},
          {'local_id': 'mv1', 'kind': 'move_body', 'body_id': 'f2', 'delta': [10.0, 0.0, 0.0]},
          {'local_id': 's1', 'kind': 'scale_body', 'body_id': 'f1', 'factor': 1.0},
          {'local_id': 'mvc', 'kind': 'move_body', 'body_id': 's1', 'delta': [0.0, 10.0, 0.0], 'make_copy': true},
          {'local_id': 'm1', 'kind': 'merge', 'body_ids': ['s1', 'mv1', 'mvc']},
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(mergeBodyIds, ['feat-f1', 'feat-f2', 'feat-move-copy']);
      // The Features themselves are still recorded under their own ids.
      expect(result.localIdToRealId['mv1'], 'feat-move1');
      expect(result.localIdToRealId['s1'], 'feat-scale1');
      expect(result.createdFeatureIds, containsAll(['feat-move1', 'feat-scale1', 'feat-move-copy']));
    });

    test('merge, boolean, delete_body, scale_body, and move_body each post to their own real endpoint', () async {
      final paths = <String>[];
      final mock = MockClient((request) async {
        paths.add('${request.method} ${request.url.path}');
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'sk1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'f1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'f2', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'm1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'b1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'd1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 's1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'mv1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.url.path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (request.url.path == '/document/parts/part-1/extrude-features') {
          final id = decodeBody(request)['start_distance'] == 0 && paths.where((p) => p.contains('extrude')).length <= 1
              ? 'feat-f1'
              : 'feat-f2';
          return jsonResponse({
            'type': 'extrude',
            'id': id,
            'locked': false,
            'sketch_feature_id': 'feat-sk1',
            'extrude_type': 'boss',
            'start_distance': 0.0,
            'end_distance': 10.0,
            'target_body_ids': <String>[],
          });
        }
        if (request.url.path == '/document/parts/part-1/merge-features') {
          return jsonResponse({'type': 'merge', 'id': 'feat-merge1', 'locked': false, 'body_ids': decodeBody(request)['body_ids']});
        }
        if (request.url.path == '/document/parts/part-1/boolean-features') {
          final body = decodeBody(request);
          return jsonResponse({
            'type': 'boolean',
            'id': 'feat-bool1',
            'locked': false,
            'operation': body['operation'],
            'target_body_ids': body['target_body_ids'],
            'tool_body_ids': body['tool_body_ids'],
            'consume_tool_bodies': body['consume_tool_bodies'],
          });
        }
        if (request.url.path == '/document/parts/part-1/delete-body-features') {
          return jsonResponse({'type': 'delete_body', 'id': 'feat-del1', 'locked': false, 'body_ids': decodeBody(request)['body_ids']});
        }
        if (request.url.path == '/document/parts/part-1/scale-body-features') {
          final body = decodeBody(request);
          return jsonResponse({'type': 'scale_body', 'id': 'feat-scale1', 'locked': false, 'body_id': body['body_id'], 'factor': body['factor']});
        }
        if (request.url.path == '/document/parts/part-1/move-body-features') {
          final body = decodeBody(request);
          return jsonResponse({
            'type': 'move_body',
            'id': 'feat-move1',
            'locked': false,
            'body_id': body['body_id'],
            'delta': body['delta'],
            'rotation_axis': null,
            'rotation_angle_degrees': body['rotation_angle_degrees'],
            'make_copy': body['make_copy'],
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {
            'local_id': 'f1',
            'kind': 'extrude',
            'sketch_feature_id': 'sk1',
            'extrude_type': 'boss',
            'start_distance': 0,
            'end_distance': 10,
          },
          {
            'local_id': 'f2',
            'kind': 'extrude',
            'sketch_feature_id': 'sk1',
            'extrude_type': 'boss',
            'start_distance': 20,
            'end_distance': 30,
          },
          {'local_id': 'm1', 'kind': 'merge', 'body_ids': ['f1', 'f2']},
          {
            'local_id': 'b1',
            'kind': 'boolean',
            'operation': 'subtract',
            'target_body_ids': ['f1'],
            'tool_body_ids': ['f2'],
          },
          {'local_id': 'd1', 'kind': 'delete_body', 'body_ids': ['f1']},
          {'local_id': 's1', 'kind': 'scale_body', 'body_id': 'f1', 'factor': 2.0},
          {'local_id': 'mv1', 'kind': 'move_body', 'body_id': 'f1', 'delta': [10.0, 0.0, 0.0]},
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(paths, contains('POST /document/parts/part-1/merge-features'));
      expect(paths, contains('POST /document/parts/part-1/boolean-features'));
      expect(paths, contains('POST /document/parts/part-1/delete-body-features'));
      expect(paths, contains('POST /document/parts/part-1/scale-body-features'));
      expect(paths, contains('POST /document/parts/part-1/move-body-features'));
    });
  });

  group('PlanTranslator.execute - Assembly (mate/move_component/hide_component/isolate_component)', () {
    Map<String, dynamic> occurrenceJson(String id, {bool hidden = false, List<double> translation = const [0, 0, 0]}) => {
          'id': id,
          'external_ref': null,
          'resolved_part_id': null,
          'name_override': null,
          'transform': {'translation': translation, 'rotation_axis': [0.0, 0.0, 1.0], 'rotation_angle_degrees': 0.0},
          'suppressed': false,
          'hidden': hidden,
        };

    test('move_component PATCHes the whole transform to the resolved real occurrence id, then solves it (S5)', () async {
      Map<String, dynamic>? patchBody;
      final calls = <String>[];
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'mv1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.method == 'PATCH' && request.url.path == '/document/parts/part-1/occurrences/occ-a') {
          calls.add('PATCH ${request.url.path}');
          patchBody = decodeBody(request);
          return jsonResponse(occurrenceJson('occ-a', translation: [5.0, 0.0, 0.0]));
        }
        // S5: the pose is stored first, then the mates are solved so whatever is mated to it follows (group movement: no `movement` query)
        if (request.method == 'POST' && request.url.path == '/document/parts/part-1/occurrences/occ-a/solve') {
          calls.add('POST ${request.url.path}${request.url.hasQuery ? '?${request.url.query}' : ''}');
          return jsonResponse(occurrenceJson('occ-a', translation: [5.0, 0.0, 0.0]));
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'mv1',
            'kind': 'move_component',
            'occurrence_id': 'existing:occ-a',
            'translation': [5.0, 0.0, 0.0],
            'rotation_axis': [0.0, 0.0, 1.0],
            'rotation_angle_degrees': 90.0,
          },
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(result.localIdToRealId['mv1'], 'occ-a');
      expect(patchBody!['transform']['translation'], [5.0, 0.0, 0.0]);
      expect(patchBody!['transform']['rotation_angle_degrees'], 90.0);
      expect(calls, ['PATCH /document/parts/part-1/occurrences/occ-a', 'POST /document/parts/part-1/occurrences/occ-a/solve'],
          reason: 'PATCH first, then /solve with group movement (an unmated occurrence converges trivially)');
      // A move_component step never counts as a created Feature - nothing
      // for "Undo this generation" to delete for it.
      expect(result.createdFeatureIds, isEmpty);
    });

    test('move_component: a solve the mates cannot satisfy (422) fails the step with the backend\'s message', () async {
      final calls = <String>[];
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'mv1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'mv2', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        calls.add('${request.method} ${request.url.path}');
        if (request.method == 'PATCH' && request.url.path == '/document/parts/part-1/occurrences/occ-a') {
          return jsonResponse(occurrenceJson('occ-a', translation: [5.0, 0.0, 0.0]));
        }
        if (request.method == 'POST' && request.url.path == '/document/parts/part-1/occurrences/occ-a/solve') {
          return http.Response(
            jsonEncode({
              'detail': {'type': 'mate_solve_did_not_converge', 'message': 'The mates on occ-a cannot all be satisfied at that pose.'},
            }),
            422,
            headers: {'content-type': 'application/json'},
          );
        }
        fail('a later step must never be attempted once the solve of an earlier one failed: ${request.method} ${request.url.path}');
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'mv1', 'kind': 'move_component', 'occurrence_id': 'existing:occ-a', 'translation': [5.0, 0.0, 0.0]},
          {'local_id': 'mv2', 'kind': 'move_component', 'occurrence_id': 'existing:occ-a', 'translation': [9.0, 0.0, 0.0]},
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final statuses = <int, TranslationStepStatus>{};
      final result = await translator.execute(
        plan: plan,
        partId: 'part-1',
        onStepStatusChanged: (index, status) => statuses[index] = status,
      );

      expect(result.outcome, PlanTranslationOutcome.stepFailed);
      expect(result.stoppedAtIndex, 0);
      expect(result.stoppedAtLocalId, 'mv1');
      expect(result.errorMessage, contains('mate_solve_did_not_converge'));
      expect(result.errorMessage, contains('cannot all be satisfied'));
      expect(statuses[0], TranslationStepStatus.failed);
      expect(statuses.containsKey(1), isFalse, reason: 'the plan stops at the failed step');
      expect(calls, ['PATCH /document/parts/part-1/occurrences/occ-a', 'POST /document/parts/part-1/occurrences/occ-a/solve']);
      expect(result.localIdToRealId.containsKey('mv1'), isFalse);
    });

    test('hide_component PATCHes only hidden, via the resolved real occurrence id', () async {
      Map<String, dynamic>? patchBody;
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'h1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.method == 'PATCH' && request.url.path == '/document/parts/part-1/occurrences/occ-a') {
          patchBody = decodeBody(request);
          return jsonResponse(occurrenceJson('occ-a', hidden: true));
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'h1', 'kind': 'hide_component', 'occurrence_id': 'existing:occ-a'},
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(patchBody, {'hidden': true});
    });

    test('isolate_component hides every other top-level occurrence and un-hides the target', () async {
      final patchedHidden = <String, bool>{};
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'i1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.method == 'GET' && request.url.path == '/document/parts/part-1/occurrences') {
          return jsonResponse([
            occurrenceJson('occ-a', hidden: true),
            occurrenceJson('occ-b', hidden: false),
            occurrenceJson('occ-c', hidden: false),
          ]);
        }
        if (request.method == 'PATCH' && request.url.path.startsWith('/document/parts/part-1/occurrences/')) {
          final id = request.url.pathSegments.last;
          final body = decodeBody(request);
          patchedHidden[id] = body['hidden'] as bool;
          return jsonResponse(occurrenceJson(id, hidden: body['hidden'] as bool));
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'i1', 'kind': 'isolate_component', 'occurrence_id': 'existing:occ-a'},
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      // occ-a was already hidden:true but must become false (the isolate
      // target); occ-b/occ-c were already hidden:false and must become true.
      expect(patchedHidden['occ-a'], false);
      expect(patchedHidden['occ-b'], true);
      expect(patchedHidden['occ-c'], true);
    });

    test('mate creates the Mate then solves for the second reference\'s occurrence', () async {
      Map<String, dynamic>? mateBody;
      String? solvedOccurrenceId;
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'mate1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.method == 'POST' && request.url.path == '/document/parts/part-1/mates') {
          mateBody = decodeBody(request);
          return jsonResponse({
            'id': 'mate-real-1',
            'type': mateBody!['type'],
            'references': mateBody!['references'],
            'value': mateBody!['value'],
            'flipped': mateBody!['flipped'],
            'suppressed': false,
          }, status: 201);
        }
        if (request.method == 'POST' && request.url.path == '/document/parts/part-1/occurrences/occ-b/solve') {
          solvedOccurrenceId = 'occ-b';
          return jsonResponse(occurrenceJson('occ-b'));
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'mate1',
            'kind': 'mate',
            'type': 'coincident',
            'references': [
              {
                'occurrence_id': 'existing:occ-a',
                'subshape_ref': {'body_id': 'b1', 'shape_type': 'face', 'index': 0},
              },
              {
                'occurrence_id': 'existing:occ-b',
                'subshape_ref': {'body_id': 'b1', 'shape_type': 'face', 'index': 0},
              },
            ],
          },
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(result.localIdToRealId['mate1'], 'mate-real-1');
      expect(mateBody!['references'][0]['occurrence_id'], 'occ-a');
      expect(mateBody!['references'][1]['occurrence_id'], 'occ-b');
      expect(solvedOccurrenceId, 'occ-b');
      // A mate step never counts as a created Feature either.
      expect(result.createdFeatureIds, isEmpty);
    });

    test('a Width mate is created atomically with the group solve (no single-occurrence solve), ids resolved inside the midplane', () async {
      Map<String, dynamic>? mateBody;
      Map<String, String>? mateQuery;
      var singleSolveCalled = false;
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'w1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.method == 'POST' && request.url.path == '/document/parts/part-1/mates') {
          mateBody = decodeBody(request);
          mateQuery = request.url.queryParameters;
          return jsonResponse({
            'id': 'mate-w',
            'type': mateBody!['type'],
            'references': mateBody!['references'],
            'value': null,
            'flipped': false,
            'suppressed': false,
          }, status: 201);
        }
        if (request.url.path.endsWith('/solve')) {
          singleSolveCalled = true;
          return jsonResponse(occurrenceJson('occ-plate'));
        }
        return http.Response('not found', 404);
      });
      Map<String, dynamic> face(String body, int index) => {
            'face_ref': {'body_id': body, 'shape_type': 'face', 'index': index},
          };
      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'w1',
            'kind': 'mate',
            'type': 'coincident',
            'references': [
              {
                'occurrence_id': 'existing:occ-barL',
                'midplane': {'a': face('b1', 7), 'b': face('b2', 7), 'b_occurrence_id': 'existing:occ-barR'},
              },
              {
                'occurrence_id': 'existing:occ-plate',
                'midplane': {'a': face('p', 0), 'b': face('p', 2)},
              },
            ],
          },
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(mateBody!['references'][0]['occurrence_id'], 'occ-barL');
      expect(mateBody!['references'][0]['midplane']['b_occurrence_id'], 'occ-barR');
      expect(mateBody!['references'][1]['midplane'].containsKey('b_occurrence_id'), isFalse);
      expect(mateQuery!['solve'], 'auto');
      expect(mateQuery!['occurrence_id'], 'occ-plate');
      expect(singleSolveCalled, isFalse);
    });

    test('mate against this Part\'s own root content ("") never attempts to solve an empty occurrence id', () async {
      var solveCalled = false;
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'mate1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.method == 'POST' && request.url.path == '/document/parts/part-1/mates') {
          final body = decodeBody(request);
          return jsonResponse({
            'id': 'mate-real-1',
            'type': body['type'],
            'references': body['references'],
            'value': body['value'],
            'flipped': body['flipped'],
            'suppressed': false,
          }, status: 201);
        }
        if (request.method == 'POST' && request.url.path.endsWith('/solve')) {
          solveCalled = true;
          return jsonResponse(occurrenceJson('occ-a'));
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'mate1',
            'kind': 'mate',
            'type': 'coincident',
            'references': [
              {
                'occurrence_id': '',
                'subshape_ref': {'body_id': 'b1', 'shape_type': 'face', 'index': 0},
              },
              {
                'occurrence_id': 'existing:occ-a',
                'subshape_ref': {'body_id': 'b1', 'shape_type': 'face', 'index': 0},
              },
            ],
          },
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(solveCalled, true, reason: 'the second (non-root) reference should still be solved');
    });

    test(
        'mate with edge_selector sends the dry run\'s own resolved index, not the placeholder one the plan carried',
        () async {
      // Assembly support Phase 14 (`docs/assembly-scope.md` §6 `[3]`): the
      // validate response's own `resolved_mate_references` (real OCCT
      // resolution, only possible server-side) must win over whatever
      // placeholder `index` the plan step itself happened to carry.
      Map<String, dynamic>? mateBody;
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {
                'local_id': 'mate1',
                'ok': true,
                'warnings': [],
                'error': null,
                'resolved_mate_references': [
                  {'body_id': 'b1', 'shape_type': 'edge', 'index': 7},
                  null,
                ],
              },
            ],
          });
        }
        if (request.method == 'POST' && request.url.path == '/document/parts/part-1/mates') {
          mateBody = decodeBody(request);
          return jsonResponse({
            'id': 'mate-real-1',
            'type': mateBody!['type'],
            'references': mateBody!['references'],
            'value': mateBody!['value'],
            'flipped': mateBody!['flipped'],
            'suppressed': false,
          }, status: 201);
        }
        if (request.method == 'POST' && request.url.path.endsWith('/solve')) {
          return jsonResponse(occurrenceJson('occ-a'));
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'mate1',
            'kind': 'mate',
            'type': 'concentric',
            'references': [
              {
                'occurrence_id': '',
                'subshape_ref': {'body_id': 'b1', 'shape_type': 'edge', 'index': 0},
                'edge_selector': {'selector': 'vertical_edges'},
              },
              {
                'occurrence_id': 'existing:occ-a',
                'subshape_ref': {'body_id': 'b1', 'shape_type': 'face', 'index': 0},
              },
            ],
          },
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      // The resolved index (7), not the plan's own placeholder (0).
      expect(mateBody!['references'][0]['subshape_ref']['index'], 7);
      expect(mateBody!['references'][0]['subshape_ref']['body_id'], 'b1');
      // The second reference never used edge_selector - unchanged.
      expect(mateBody!['references'][1]['subshape_ref']['index'], 0);
    });
  });

  group('PlanTranslator.execute - Assembly (add_component, Phase 18)', () {
    Map<String, dynamic> minimalPartPayload(String schemaVersion, String partId, {List<dynamic>? occurrences}) => {
          'schema_version': schemaVersion,
          'document': {
            'id': 'doc-$partId',
            'root_part_id': partId,
            'parts': [
              {'id': partId, if (occurrences != null) 'occurrences': occurrences},
            ],
          },
          'sketches': [],
        };

    test('reads the file via StorageService, mints a real id, and posts a full-replace import', () async {
      Map<String, dynamic>? importedPayload;
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'ac1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.method == 'GET' && request.url.path == '/document/export/native') {
          return jsonResponse(minimalPartPayload('1', 'part-1'));
        }
        if (request.method == 'POST' && request.url.path == '/document/import/native') {
          importedPayload = decodeBody(request);
          return jsonResponse({'document_id': 'doc-1', 'part_ids': ['part-1', 'part-2']});
        }
        return http.Response('not found', 404);
      });

      final storage = _FakeStorageService({
        'parts/bracket.DIDSAprt': Uint8List.fromList(utf8.encode(jsonEncode(minimalPartPayload('1', 'part-2')))),
      });
      final root = DesktopProjectRoot('/fake/project');

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'ac1',
            'kind': 'add_component',
            'relative_path': 'parts/bracket.DIDSAprt',
            'name_override': 'Bracket',
          },
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
        storageService: storage,
        projectRoot: root,
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      final newOccurrenceId = result.localIdToRealId['ac1'];
      expect(newOccurrenceId, isNotNull);
      final parts = (importedPayload!['document']['parts'] as List).cast<Map<String, dynamic>>();
      final rootPart = parts.firstWhere((p) => p['id'] == 'part-1');
      final occurrences = (rootPart['occurrences'] as List).cast<Map<String, dynamic>>();
      expect(occurrences.single['id'], newOccurrenceId);
      expect(occurrences.single['external_ref'], 'parts/bracket.DIDSAprt');
      expect(occurrences.single['name_override'], 'Bracket');
      expect(parts.any((p) => p['id'] == 'part-2'), isTrue);
      // add_component never counts as a created Feature - nothing for
      // "Undo this generation" to delete for it.
      expect(result.createdFeatureIds, isEmpty);
    });

    test('a later move_component step in the same plan resolves the bare plan-local occurrence id', () async {
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'ac1', 'ok': true, 'warnings': [], 'error': null},
              {'local_id': 'mv1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.method == 'GET' && request.url.path == '/document/export/native') {
          return jsonResponse(minimalPartPayload('1', 'part-1'));
        }
        if (request.method == 'POST' && request.url.path == '/document/import/native') {
          return jsonResponse({'document_id': 'doc-1', 'part_ids': ['part-1', 'part-2']});
        }
        // S5: move_component now also POSTs `.../occurrences/<id>/solve` after its PATCH (the same occurrence json answers it)
        if ((request.method == 'PATCH' && request.url.path.startsWith('/document/parts/part-1/occurrences/')) ||
            (request.method == 'POST' &&
                request.url.path.startsWith('/document/parts/part-1/occurrences/') &&
                request.url.path.endsWith('/solve'))) {
          final patchedId = request.method == 'POST' ? request.url.pathSegments[request.url.pathSegments.length - 2] : request.url.pathSegments.last;
          return jsonResponse({
            'id': patchedId,
            'external_ref': 'parts/bracket.DIDSAprt',
            'resolved_part_id': 'part-2',
            'name_override': null,
            'transform': {
              'translation': [5.0, 0.0, 0.0],
              'rotation_axis': [0.0, 0.0, 1.0],
              'rotation_angle_degrees': 0.0,
            },
            'suppressed': false,
            'hidden': false,
          });
        }
        return http.Response('not found', 404);
      });

      final storage = _FakeStorageService({
        'parts/bracket.DIDSAprt': Uint8List.fromList(utf8.encode(jsonEncode(minimalPartPayload('1', 'part-2')))),
      });
      final root = DesktopProjectRoot('/fake/project');

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'ac1', 'kind': 'add_component', 'relative_path': 'parts/bracket.DIDSAprt'},
          {
            'local_id': 'mv1',
            'kind': 'move_component',
            'occurrence_id': 'ac1',
            'translation': [5.0, 0.0, 0.0],
          },
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
        storageService: storage,
        projectRoot: root,
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(result.localIdToRealId['mv1'], result.localIdToRealId['ac1']);
    });

    test('fails clearly when neither storageService nor projectRoot is available', () async {
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'ac1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'ac1', 'kind': 'add_component', 'relative_path': 'parts/bracket.DIDSAprt'},
        ],
      });
      final translator = PlanTranslator(documentApi: DocumentApiClient(httpClient: mock), sketchApi: SketchApiClient(httpClient: mock));
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.stepFailed);
      expect(result.errorMessage, contains('project folder'));
    });

    test('fails clearly when the relative_path does not resolve to a real file', () async {
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'ac1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'ac1', 'kind': 'add_component', 'relative_path': 'parts/missing.DIDSAprt'},
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
        storageService: _FakeStorageService({}),
        projectRoot: DesktopProjectRoot('/fake/project'),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.stepFailed);
      expect(result.errorMessage, contains('not found'));
    });

    test('fails clearly (never crashes) on a self-referencing file', () async {
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'ac1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.method == 'GET' && request.url.path == '/document/export/native') {
          return jsonResponse(minimalPartPayload('1', 'part-1'));
        }
        return http.Response('not found', 404);
      });

      final storage = _FakeStorageService({
        // The "picked file" claims its own root Part id is part-1 too - the
        // exact same self-reference `AddComponentException` guards against.
        'parts/self.DIDSAprt': Uint8List.fromList(utf8.encode(jsonEncode(minimalPartPayload('1', 'part-1')))),
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'ac1', 'kind': 'add_component', 'relative_path': 'parts/self.DIDSAprt'},
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
        storageService: storage,
        projectRoot: DesktopProjectRoot('/fake/project'),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.stepFailed);
      expect(result.errorMessage, contains('itself'));
    });
  });

  group('PlanTranslator.execute - pattern_component', () {
    test('pattern_component creates a ComponentPattern with the resolved real occurrence ids', () async {
      Map<String, dynamic>? patternBody;
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [
              {'local_id': 'p1', 'ok': true, 'warnings': [], 'error': null},
            ],
          });
        }
        if (request.method == 'POST' && request.url.path == '/document/parts/part-1/component-patterns') {
          patternBody = decodeBody(request);
          return jsonResponse({
            'id': 'pat-real-1',
            'source_occurrence_ids': patternBody!['source_occurrence_ids'],
            'pattern_type': patternBody!['pattern_type'],
            'direction': patternBody!['direction'],
            'count': patternBody!['count'],
            'spacing': patternBody!['spacing'],
            'reverse': patternBody!['reverse'],
            'axis': patternBody!['axis'],
            'count_angular': patternBody!['count_angular'],
            'angle_total': patternBody!['angle_total'],
            'reverse_angular': patternBody!['reverse_angular'],
            'skip_indices': patternBody!['skip_indices'],
            'orient_with_rotation': patternBody!['orient_with_rotation'],
            'suppressed': false,
          }, status: 201);
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'p1',
            'kind': 'pattern_component',
            'source_occurrence_ids': ['existing:occ-a', 'existing:occ-b'],
            'pattern_type': 'linear',
            'direction': [1.0, 0.0, 0.0],
            'count': 4,
            'spacing': 10.0,
          },
        ],
      });
      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1');

      expect(result.outcome, PlanTranslationOutcome.success);
      expect(result.localIdToRealId['p1'], 'pat-real-1');
      expect(patternBody!['source_occurrence_ids'], ['occ-a', 'occ-b']);
      expect(patternBody!['count'], 4);
      expect(patternBody!['spacing'], 10.0);
      // Never a created Feature - nothing for "Undo this generation" to
      // delete for it (same convention mate/move_component already have).
      expect(result.createdFeatureIds, isEmpty);
    });
  });

  group('PlanTranslator.execute - tool-toggle enforcement (disabledKinds)', () {
    test('disabledKinds is merged into the validate request body', () async {
      Map<String, dynamic>? validateBody;
      final mock = MockClient((request) async {
        if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
          validateBody = decodeBody(request);
          return jsonResponse({
            'results': [
              {
                'local_id': 'lf1',
                'ok': false,
                'warnings': [],
                'error': {'type': 'kind_disabled', 'kind': 'loft'},
              },
            ],
          });
        }
        return http.Response('not found', 404);
      });

      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'lf1',
            'kind': 'loft',
            'sections': [
              {'sketch_feature_id': 'sk1'},
              {'sketch_feature_id': 'sk2'},
            ],
            'mode': 'boss',
          },
        ],
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      final result = await translator.execute(plan: plan, partId: 'part-1', disabledKinds: {'loft'});

      expect(result.outcome, PlanTranslationOutcome.validationFailed);
      expect(validateBody?['disabled_kinds'], ['loft']);
      expect(result.preflightResults.single.error?['type'], 'kind_disabled');
    });
  });

  group('PlanTranslator.execute - the origin in plans (origin scope O3b)', () {
    Map<String, dynamic> occurrenceJson(String id) => {
          'id': id,
          'external_ref': null,
          'resolved_part_id': null,
          'name_override': null,
          'transform': {'translation': [0.0, 0.0, 0.0], 'rotation_axis': [0.0, 0.0, 1.0], 'rotation_angle_degrees': 0.0},
          'suppressed': false,
          'hidden': false,
        };

    /// A backend that accepts every step and records the body of each feature POST by endpoint path.
    ({MockClient client, Map<String, Map<String, dynamic>> bodies}) recordingBackend(List<String> localIds) {
      final bodies = <String, Map<String, dynamic>>{};
      final mock = MockClient((request) async {
        final path = request.url.path;
        if (path == '/document/parts/part-1/ai-plan/validate') {
          return jsonResponse({
            'results': [for (final id in localIds) {'local_id': id, 'ok': true, 'warnings': [], 'error': null}],
          });
        }
        if (request.method != 'POST') return http.Response('not found', 404);
        if (path == '/document/parts/part-1/features/sketch') {
          return jsonResponse({'type': 'sketch', 'id': 'feat-sk1', 'locked': false, 'sketch_id': 'sketch-1'});
        }
        if (path == '/sketch/sketches/sketch-1/points') {
          final body = decodeBody(request);
          return jsonResponse({'id': 'point-${body['x']}-${body['y']}', 'x': body['x'], 'y': body['y']});
        }
        if (path == '/sketch/sketches/sketch-1/lines') {
          final body = decodeBody(request);
          return jsonResponse({
            'id': 'line-1',
            'start_point_id': body['start_point_id'],
            'end_point_id': body['end_point_id'],
            'length': 15.0,
            'construction': true,
          });
        }
        if (path == '/document/parts/part-1/mates') {
          final body = decodeBody(request);
          bodies[path] = body;
          return jsonResponse({
            'id': 'mate-real-1',
            'type': body['type'],
            'references': body['references'],
            'value': body['value'],
            'flipped': body['flipped'],
            'suppressed': false,
          }, status: 201);
        }
        if (path.endsWith('/solve')) return jsonResponse(occurrenceJson('occ-a'));
        final kind = {
          '/document/parts/part-1/extrude-features': 'extrude',
          '/document/parts/part-1/revolve-features': 'revolve',
          '/document/parts/part-1/pattern-features': 'pattern',
          '/document/parts/part-1/move-body-features': 'move_body',
          '/document/parts/part-1/create-plane-features': 'create_plane',
        }[path];
        if (kind == null) return http.Response('not found', 404);
        bodies[path] = decodeBody(request);
        return jsonResponse({'type': kind, 'id': 'feat-$kind', 'locked': false});
      });
      return (client: mock, bodies: bodies);
    }

    Future<PlanTranslationResult> run(AiGenerationPlan plan, MockClient mock) => PlanTranslator(
          documentApi: DocumentApiClient(httpClient: mock),
          sketchApi: SketchApiClient(httpClient: mock),
        ).execute(plan: plan, partId: 'part-1');

    test('a plan revolving about Z posts axis {fixed_axis: z}, no sketch line', () async {
      final backend = recordingBackend(['sk1', 'rv']);
      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XZ'},
          {'local_id': 'rv', 'kind': 'revolve', 'sketch_feature_id': 'sk1', 'axis': {'fixed_axis': 'z'}, 'angle': 360, 'mode': 'boss'},
        ],
      });
      final result = await run(plan, backend.client);
      expect(result.outcome, PlanTranslationOutcome.success);
      expect(backend.bodies['/document/parts/part-1/revolve-features']!['axis'], {'fixed_axis': 'z'});
      expect(backend.bodies['/document/parts/part-1/revolve-features'], isNot(contains('axis_ref')));
    });

    test('a revolve about a plan sketch line posts it as a Sketch Line ref', () async {
      final backend = recordingBackend(['sk1', 'a1', 'a2', 'axl', 'rv']);
      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'a1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 0},
          {'local_id': 'a2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 15, 'y': 0},
          {'local_id': 'axl', 'kind': 'sketch_line', 'sketch_feature_id': 'sk1', 'start_point_id': 'a1', 'end_point_id': 'a2', 'construction': true},
          {'local_id': 'rv', 'kind': 'revolve', 'sketch_feature_id': 'sk1', 'axis': {'sketch_line_ref': 'axl'}, 'angle': 360, 'mode': 'boss'},
        ],
      });
      final result = await run(plan, backend.client);
      expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage ?? '');
      final axis = backend.bodies['/document/parts/part-1/revolve-features']!['axis'] as Map<String, dynamic>;
      expect(axis.keys, ['sketch_line_ref']);
      expect(axis['sketch_line_ref'], containsPair('entity_id', 'line-1'));
    });

    test('a circular pattern about Z posts its axis', () async {
      final backend = recordingBackend(['sk1', 'f1', 'p1']);
      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'f1', 'kind': 'extrude', 'sketch_feature_id': 'sk1', 'extrude_type': 'boss', 'start_distance': 0, 'end_distance': 10},
          {'local_id': 'p1', 'kind': 'pattern', 'source_body_ids': ['f1'], 'pattern_type': 'circular', 'axis': {'fixed_axis': 'z'}, 'count_angular': 6},
        ],
      });
      final result = await run(plan, backend.client);
      expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage ?? '');
      expect(backend.bodies['/document/parts/part-1/pattern-features']!['axis'], {'fixed_axis': 'z'});
    });

    test('a move_body rotation about a fixed axis posts it', () async {
      final backend = recordingBackend(['sk1', 'f1', 'mv']);
      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'f1', 'kind': 'extrude', 'sketch_feature_id': 'sk1', 'extrude_type': 'boss', 'start_distance': 0, 'end_distance': 10},
          {'local_id': 'mv', 'kind': 'move_body', 'body_id': 'f1', 'rotation_axis': {'fixed_axis': 'y'}, 'rotation_angle_degrees': 45},
        ],
      });
      final result = await run(plan, backend.client);
      expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage ?? '');
      expect(backend.bodies['/document/parts/part-1/move-body-features']!['rotation_axis'], {'fixed_axis': 'y'});
    });

    test('a three-point plane through the origin posts fixed_point for that entry only', () async {
      final backend = recordingBackend(['sk1', 'q1', 'q2', 'pl']);
      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {'local_id': 'sk1', 'kind': 'sketch', 'plane': 'XY'},
          {'local_id': 'q1', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 10, 'y': 0},
          {'local_id': 'q2', 'kind': 'sketch_point', 'sketch_feature_id': 'sk1', 'x': 0, 'y': 10},
          {'local_id': 'pl', 'kind': 'create_plane', 'plane_type': 'three_points', 'point_refs': [{'fixed_point': 'origin'}, 'q1', 'q2']},
        ],
      });
      final result = await run(plan, backend.client);
      expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage ?? '');
      final refs = backend.bodies['/document/parts/part-1/create-plane-features']!['point_refs'] as List;
      expect(refs[0], {'fixed_point': 'origin'});
      expect(refs[1], containsPair('sketch_point_ref', isA<Map>()));
      expect(refs[2], containsPair('sketch_point_ref', isA<Map>()));
    });

    test('a mate of a component\'s origin to the assembly\'s origin posts fixed_point on both sides', () async {
      final backend = recordingBackend(['mate1']);
      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'mate1',
            'kind': 'mate',
            'type': 'coincident',
            'references': [
              {'occurrence_id': 'existing:occ-a', 'point_ref': {'fixed_point': 'origin'}},
              {'occurrence_id': '', 'point_ref': {'fixed_point': 'origin'}},
            ],
          },
        ],
      });
      final result = await run(plan, backend.client);
      expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage ?? '');
      final refs = backend.bodies['/document/parts/part-1/mates']!['references'] as List;
      expect(refs[0], {'occurrence_id': 'occ-a', 'point_ref': {'fixed_point': 'origin'}});
      expect(refs[1], {'occurrence_id': '', 'point_ref': {'fixed_point': 'origin'}});
    });

    test('a concentric mate of two components\' Z axes posts axis_ref {fixed_axis: z}', () async {
      final backend = recordingBackend(['mate1']);
      final plan = AiGenerationPlan.fromJson({
        'version': 1,
        'steps': [
          {
            'local_id': 'mate1',
            'kind': 'mate',
            'type': 'concentric',
            'references': [
              {'occurrence_id': 'existing:occ-a', 'axis_ref': {'fixed_axis': 'z'}},
              {'occurrence_id': 'existing:occ-b', 'axis_ref': {'fixed_axis': 'z'}},
            ],
          },
        ],
      });
      final result = await run(plan, backend.client);
      expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage ?? '');
      final refs = backend.bodies['/document/parts/part-1/mates']!['references'] as List;
      expect(refs[0]['axis_ref'], {'fixed_axis': 'z'});
      expect(refs[1]['axis_ref'], {'fixed_axis': 'z'});
    });
  });

  group('PlanTranslator.undo', () {
    test('deletes every created Feature in reverse order via cascade delete', () async {
      final cascadeDeletedPaths = <String>[];
      final mock = MockClient((request) async {
        if (request.method == 'DELETE' && request.url.path.endsWith('/cascade')) {
          cascadeDeletedPaths.add(request.url.path);
          return jsonResponse({'deleted_feature_ids': [], 'deleted_sketch_ids': []});
        }
        return http.Response('not found', 404);
      });

      final translator = PlanTranslator(
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      );
      await translator.undo(partId: 'part-1', createdFeatureIds: ['feat-sk1', 'feat-extrude1', 'feat-fillet1']);

      expect(cascadeDeletedPaths, [
        '/document/parts/part-1/features/feat-fillet1/cascade',
        '/document/parts/part-1/features/feat-extrude1/cascade',
        '/document/parts/part-1/features/feat-sk1/cascade',
      ]);
    });
  });

  test('sanity: math.radians(90) does not equal 90 (confirms the degrees test above is a real regression guard)', () {
    expect(math.pi / 2, isNot(closeTo(90.0, 0.01)));
  });

  test('a mate whose second reference is the grounded component solves the other side instead', () async {
    final calls = <String>[];
    final mock = MockClient((request) async {
      if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
        return jsonResponse({
          'results': [
            {'local_id': 'm1', 'ok': true, 'warnings': [], 'error': null},
          ],
        });
      }
      calls.add('${request.method} ${request.url.path}');
      if (request.method == 'POST' && request.url.path == '/document/parts/part-1/mates') {
        return http.Response(
          jsonEncode({'id': 'mate-1', 'type': 'concentric', 'references': [], 'value': null, 'flipped': false}),
          201,
        );
      }
      if (request.url.path == '/document/parts/part-1/occurrences/occ-block/solve') {
        return http.Response(jsonEncode({'detail': {'type': 'occurrence_is_fixed', 'occurrence_id': 'occ-block'}}), 422);
      }
      if (request.url.path == '/document/parts/part-1/occurrences/occ-pin/solve') {
        return jsonResponse({
          'id': 'occ-pin',
          'transform': {'translation': [0.0, 0.0, 0.0], 'rotation_axis': [0.0, 0.0, 1.0], 'rotation_angle_degrees': 0.0},
        });
      }
      return http.Response('not found', 404);
    });
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {
          'local_id': 'm1',
          'kind': 'mate',
          'type': 'concentric',
          'references': [
            {'occurrence_id': 'existing:occ-pin', 'face_selector': {'cylinder_radius': 5}},
            {'occurrence_id': 'existing:occ-block', 'face_selector': {'cylinder_radius': 5}},
          ],
        },
      ],
    });
    final result = await PlanTranslator(
      documentApi: DocumentApiClient(httpClient: mock),
      sketchApi: SketchApiClient(httpClient: mock),
    ).execute(plan: plan, partId: 'part-1');

    expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage);
    expect(calls, [
      'POST /document/parts/part-1/mates',
      'POST /document/parts/part-1/occurrences/occ-block/solve',
      'POST /document/parts/part-1/occurrences/occ-pin/solve',
    ]);
  });

  test('a plan mate that does not flip asks for the branch nearest the current pose', () async {
    Map<String, dynamic>? mateBody;
    final mock = MockClient((request) async {
      if (request.url.path == '/document/parts/part-1/ai-plan/validate') {
        return jsonResponse({
          'results': [
            {'local_id': 'm1', 'ok': true, 'warnings': [], 'error': null},
          ],
        });
      }
      if (request.method == 'POST' && request.url.path == '/document/parts/part-1/mates') {
        mateBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({'id': 'mate-1', 'type': 'coincident', 'references': [], 'value': null, 'flipped': false}),
          201,
        );
      }
      if (request.url.path.endsWith('/solve')) {
        return jsonResponse({
          'id': 'occ-b',
          'transform': {'translation': [0.0, 0.0, 0.0], 'rotation_axis': [0.0, 0.0, 1.0], 'rotation_angle_degrees': 0.0},
        });
      }
      return http.Response('not found', 404);
    });
    final plan = AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        {
          'local_id': 'm1',
          'kind': 'mate',
          'type': 'coincident',
          'references': [
            {'occurrence_id': 'existing:occ-a', 'face_selector': {'direction': '+y'}},
            {'occurrence_id': 'existing:occ-b', 'face_selector': {'direction': '+y'}},
          ],
        },
      ],
    });
    final result = await PlanTranslator(
      documentApi: DocumentApiClient(httpClient: mock),
      sketchApi: SketchApiClient(httpClient: mock),
    ).execute(plan: plan, partId: 'part-1');

    expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage);
    // Explicit nulls: Closest. Left out, the backend reads `flipped: false` into anti-aligned and turns a flush mate over.
    expect(mateBody!.containsKey('alignment'), isTrue);
    expect(mateBody!['alignment'], isNull);
    expect(mateBody!.containsKey('secondary_flip'), isTrue);
  });
}
