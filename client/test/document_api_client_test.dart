import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart' show ApiException;

/// Prompt A3: tests for the array-of-Bodies `/mesh` response shape Prompt
/// A1 introduced - `BodyMeshDto.fromJson` directly, plus `getPartMesh`'s
/// end-to-end array parsing via a [MockClient] (no real network, no
/// `flutter_scene` dependency - this file, unlike most of `client/test/`,
/// has none in its import chain, so it actually runs in a sandbox with no
/// working `flutter_gpu`/`flutter_scene` SDK).
void main() {
  group('BodyMeshDto.fromJson', () {
    test('parses body_id/source/mesh from a single JSON object', () {
      final dto = BodyMeshDto.fromJson({
        'body_id': 'boss-1',
        'source': 'computed',
        'mesh': {
          'vertices': [
            [0.0, 0.0, 0.0],
            [1.0, 0.0, 0.0],
            [0.0, 1.0, 0.0],
          ],
          'normals': [
            [0.0, 0.0, 1.0],
            [0.0, 0.0, 1.0],
            [0.0, 0.0, 1.0],
          ],
          'triangle_indices': [
            [0, 1, 2],
          ],
          'face_ids': [7],
        },
      });

      expect(dto.bodyId, 'boss-1');
      expect(dto.source, 'computed');
      expect(dto.mesh.vertices.length, 3);
      expect(dto.mesh.faceIds, [7]);
      expect(dto.hidden, isFalse);
    });

    test('placeholder entry parses the same way as a computed one', () {
      final dto = BodyMeshDto.fromJson({
        'body_id': 'placeholder',
        'source': 'placeholder',
        'mesh': {
          'vertices': [
            [0.0, 0.0, 0.0],
          ],
          'normals': [
            [0.0, 0.0, 1.0],
          ],
          'triangle_indices': <List<int>>[],
        },
      });

      expect(dto.bodyId, 'placeholder');
      expect(dto.source, 'placeholder');
    });

    test('on-device follow-up: parses hidden: true instead of the entry being omitted', () {
      final dto = BodyMeshDto.fromJson({
        'body_id': 'boss-1',
        'source': 'computed',
        'hidden': true,
        'mesh': {
          'vertices': [
            [0.0, 0.0, 0.0],
          ],
          'normals': [
            [0.0, 0.0, 1.0],
          ],
          'triangle_indices': <List<int>>[],
        },
      });

      expect(dto.hidden, isTrue);
    });

    test('defaults hidden to false when the key is absent (older fixtures)', () {
      final dto = BodyMeshDto.fromJson({
        'body_id': 'boss-1',
        'source': 'computed',
        'mesh': {
          'vertices': [
            [0.0, 0.0, 0.0],
          ],
          'normals': [
            [0.0, 0.0, 1.0],
          ],
          'triangle_indices': <List<int>>[],
        },
      });

      expect(dto.hidden, isFalse);
    });

    test('bug fix: parses is_surface: true for a SurfaceFeature entry', () {
      final dto = BodyMeshDto.fromJson({
        'body_id': 'surf-1',
        'source': 'computed',
        'is_surface': true,
        'mesh': {
          'vertices': [
            [0.0, 0.0, 0.0],
          ],
          'normals': [
            [0.0, 0.0, 1.0],
          ],
          'triangle_indices': <List<int>>[],
        },
      });

      expect(dto.isSurface, isTrue);
    });

    test('defaults is_surface to false when the key is absent (older fixtures/real solid Bodies)', () {
      final dto = BodyMeshDto.fromJson({
        'body_id': 'boss-1',
        'source': 'computed',
        'mesh': {
          'vertices': [
            [0.0, 0.0, 0.0],
          ],
          'normals': [
            [0.0, 0.0, 1.0],
          ],
          'triangle_indices': <List<int>>[],
        },
      });

      expect(dto.isSurface, isFalse);
    });

    test('on-device feedback: parses face_edge_ids (one list per face)', () {
      final dto = BodyMeshDto.fromJson({
        'body_id': 'boss-1',
        'source': 'computed',
        'mesh': {
          'vertices': [
            [0.0, 0.0, 0.0],
          ],
          'normals': [
            [0.0, 0.0, 1.0],
          ],
          'triangle_indices': <List<int>>[],
          'face_edge_ids': [
            [0, 1, 2, 3],
            [3, 4, 5, 6],
          ],
        },
      });

      expect(dto.mesh.faceEdgeIds, [
        [0, 1, 2, 3],
        [3, 4, 5, 6],
      ]);
    });

    group("an edge's id is the server's number for it:", () {
      // Three edges, the middle one of two pieces; the server counts one without length after the first.
      MeshDto read(Map<String, dynamic> lists) => MeshDto.fromJson({
            'vertices': <List<double>>[],
            'normals': <List<double>>[],
            'triangle_indices': <List<int>>[],
            'edges': List.filled(24, 0.0),
            'edge_ids': [0, 1, 1, 2],
            'face_edge_ids': [
              [0, 1],
              <int>[],
              [1, 2],
            ],
            ...lists,
          });
      const asSent = [0, 1, 1, 2];

      test('edge_ref_indices is used for the edges and those round a face alike', () {
        final mesh = read({
          'edge_ref_indices': [0, 2, 3],
          'edge_kinds': ['line', 'circle', 'other'],
        });
        expect(mesh.edgeIds, [0, 2, 2, 3]);
        expect(mesh.faceEdgeIds, [
          [0, 2],
          <int>[],
          [2, 3],
        ]);
        expect(mesh.edgeKinds, {0: 'line', 2: 'circle', 3: 'other'});
      });

      test('they stay as they are from an older server, and for a body that is only a mesh', () {
        for (final lists in [
          <String, dynamic>{},
          {'edge_ref_indices': <int>[], 'edge_kinds': <String>[]},
          {'edge_ref_indices': null, 'edge_kinds': null},
        ]) {
          final mesh = read(lists);
          expect(mesh.edgeIds, asSent);
          expect(mesh.faceEdgeIds.last, [1, 2]);
          expect(mesh.edgeKinds, isEmpty);
        }
      });

      test('a list that is too short is not used at all', () {
        final mesh = read({
          'edge_ref_indices': [0, 2],
          'edge_kinds': ['line', 'line'],
        });
        expect(mesh.edgeIds, asSent);
        expect(mesh.edgeKinds, isEmpty);
      });
    });

    test('defaults face_edge_ids to [] when the key is absent (older fixtures)', () {
      final dto = BodyMeshDto.fromJson({
        'body_id': 'boss-1',
        'source': 'computed',
        'mesh': {
          'vertices': [
            [0.0, 0.0, 0.0],
          ],
          'normals': [
            [0.0, 0.0, 1.0],
          ],
          'triangle_indices': <List<int>>[],
        },
      });

      expect(dto.mesh.faceEdgeIds, isEmpty);
    });
  });

  group('DocumentApiClient.getPartMesh', () {
    http.Response jsonResponse(Object body, {int status = 200}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    Map<String, dynamic> minimalMeshJson() => {
          'vertices': [
            [0.0, 0.0, 0.0],
            [1.0, 0.0, 0.0],
            [0.0, 1.0, 0.0],
          ],
          'normals': [
            [0.0, 0.0, 1.0],
            [0.0, 0.0, 1.0],
            [0.0, 0.0, 1.0],
          ],
          'triangle_indices': [
            [0, 1, 2],
          ],
        };

    test('parses a JSON array with a single computed Body', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => jsonResponse([
              {'body_id': 'boss-1', 'source': 'computed', 'mesh': minimalMeshJson()},
            ])),
      );

      final bodies = await client.getPartMesh('part-1');

      expect(bodies, hasLength(1));
      expect(bodies.single.bodyId, 'boss-1');
      expect(bodies.single.source, 'computed');
    });

    test('parses a JSON array with multiple independent Bodies', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => jsonResponse([
              {'body_id': 'boss-1', 'source': 'computed', 'mesh': minimalMeshJson()},
              {'body_id': 'boss-2', 'source': 'computed', 'mesh': minimalMeshJson()},
            ])),
      );

      final bodies = await client.getPartMesh('part-1');

      expect(bodies.map((b) => b.bodyId).toList(), ['boss-1', 'boss-2']);
    });

    test('parses the single-entry placeholder array', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => jsonResponse([
              {'body_id': 'placeholder', 'source': 'placeholder', 'mesh': minimalMeshJson()},
            ])),
      );

      final bodies = await client.getPartMesh('part-1');

      expect(bodies, hasLength(1));
      expect(bodies.single.source, 'placeholder');
    });

    test('parses an empty array (every Body hidden/skipped)', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => jsonResponse(const [])),
      );

      final bodies = await client.getPartMesh('part-1');

      expect(bodies, isEmpty);
    });

    test('still sends hidden_feature_ids as a repeated query parameter', () async {
      Uri? capturedUri;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          return jsonResponse(const []);
        }),
      );

      await client.getPartMesh('part-1', hiddenFeatureIds: ['f1', 'f2']);

      expect(capturedUri!.queryParametersAll['hidden_feature_ids'], ['f1', 'f2']);
      expect(capturedUri!.queryParametersAll.containsKey('rollback_excluded_feature_ids'), isFalse);
    });

    test(
      'bug fix: sends rollback_excluded_feature_ids as its own separate repeated query '
      'parameter, never merged with hidden_feature_ids',
      () async {
        Uri? capturedUri;
        final client = DocumentApiClient(
          httpClient: MockClient((request) async {
            capturedUri = request.url;
            return jsonResponse(const []);
          }),
        );

        await client.getPartMesh(
          'part-1',
          hiddenFeatureIds: ['hidden-1'],
          rollbackExcludedFeatureIds: ['rollback-1', 'rollback-2'],
        );

        expect(capturedUri!.queryParametersAll['hidden_feature_ids'], ['hidden-1']);
        expect(
          capturedUri!.queryParametersAll['rollback_excluded_feature_ids'],
          ['rollback-1', 'rollback-2'],
        );
      },
    );

    test('sends no query string at all when both id lists are empty', () async {
      Uri? capturedUri;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          return jsonResponse(const []);
        }),
      );

      await client.getPartMesh('part-1');

      expect(capturedUri!.query, isEmpty);
    });
  });

  // Prompt A4: target_body_ids on the create/update calls, and FeatureDto
  // round-tripping it back - the client-side half of A1's Boss/Cut body
  // targeting, now actually wired up from the 3D-viewport picker.
  group('DocumentApiClient Extrude ends and direction, Sweep walls', () {
    Map<String, dynamic> sent = {};
    final client = DocumentApiClient(
      httpClient: MockClient((request) async {
        sent = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(jsonEncode({'type': 'x', 'id': 'x-1', 'locked': false, ...sent}), 200,
            headers: {'content-type': 'application/json'});
      }),
    );
    const face = PlaneRefDto(faceRef: SubShapeRefDto(bodyId: 'b', shapeType: 'face', index: 3));

    test('are sent, and read back', () async {
      final feature = await client.createExtrudeFeature('part-1',
          sketchFeatureId: 's', extrudeType: 'boss', startDistance: 0, endDistance: 10, //
          directionRef: const AxisRefDto.fixed('z'), endType: 'up_to_face', endSide: 'negative', endRef: face);
      expect(sent['direction_ref'], {'fixed_axis': 'z'});
      expect((sent['end_type'], sent['end_side']), ('up_to_face', 'negative'));
      expect(sent['end_ref'], {
        'face_ref': {'body_id': 'b', 'shape_type': 'face', 'index': 3},
      });
      expect((feature.endType, feature.endSide, feature.endRef?.faceRef?.index), ('up_to_face', 'negative', 3));
      expect(feature.directionRef?.fixedAxis, 'z');
    });

    test('are left out when not given, and cleared only when asked', () async {
      final feature =
          await client.createExtrudeFeature('part-1', sketchFeatureId: 's', extrudeType: 'boss', startDistance: 0, endDistance: 10);
      const fields = ['direction_ref', 'end_type', 'end_side', 'end_ref'];
      expect(sent.keys.where(fields.contains), isEmpty);
      expect((feature.endType, feature.endSide, feature.endRef), ('distance', 'positive', null));
      await client.updateExtrudeFeature('part-1', 'x-1', endDistance: 4);
      expect(sent.keys.where(fields.contains), isEmpty);
      await client.updateExtrudeFeature('part-1', 'x-1', clearDirectionRef: true, clearEndRef: true);
      expect(sent, {'direction_ref': null, 'end_ref': null});
    });

    test("a Sweep's wall", () async {
      final feature = await client.createSweepFeature('part-1',
          sketchFeatureId: 's', pathRefs: const [], mode: 'boss', thickness: 2, thicknessDirection: 'symmetric');
      expect((sent['thickness'], sent['thickness_direction']), (2.0, 'symmetric'));
      expect((feature.thickness, feature.thicknessDirection), (2.0, 'symmetric'));
      await client.createSweepFeature('part-1', sketchFeatureId: 's', pathRefs: const [], mode: 'boss');
      expect(sent.keys, isNot(contains('thickness')));
      await client.updateSweepFeature('part-1', 'x-1', clearThickness: true);
      expect(sent, {'thickness': null});
      await client.updateSweepFeature('part-1', 'x-1', mode: 'cut', restore: true);
      expect(sent, {'mode': 'cut', 'restore': true});
      await client.updateExtrudeFeature('part-1', 'x-1', endDistance: 4, restore: true);
      expect(sent, {'end_distance': 4.0, 'restore': true});
    });

    test('a refusal keeps its type and reason', () async {
      final refusing = DocumentApiClient(
        httpClient: MockClient((_) async => http.Response(jsonEncode({'detail': {'type': 'invalid_end', 'reason': 'missing'}}), 422)),
      );
      await expectLater(
        refusing.updateExtrudeFeature('part-1', 'x-1', endType: 'up_to_face'),
        throwsA(isA<ApiException>()
            .having((e) => e.detailType, 'detailType', 'invalid_end')
            .having((e) => e.detail?['reason'], 'reason', 'missing')),
      );
    });
  });

  group('DocumentApiClient createExtrudeFeature/updateExtrudeFeature target_body_ids', () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    Map<String, dynamic> capturedBody = {};

    test('createExtrudeFeature sends target_body_ids, defaulting to []', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'extrude',
            'id': 'extrude-1',
            'sketch_feature_id': 'sketch-1',
            'extrude_type': 'boss',
            'start_distance': 0.0,
            'end_distance': 10.0,
            'locked': false,
            'target_body_ids': <String>[],
          });
        }),
      );

      await client.createExtrudeFeature(
        'part-1',
        sketchFeatureId: 'sketch-1',
        extrudeType: 'boss',
        startDistance: 0.0,
        endDistance: 10.0,
      );

      expect(capturedBody['target_body_ids'], <String>[]);
    });

    test('createExtrudeFeature sends explicitly picked target_body_ids', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'extrude',
            'id': 'extrude-1',
            'sketch_feature_id': 'sketch-1',
            'extrude_type': 'cut',
            'start_distance': 0.0,
            'end_distance': 10.0,
            'locked': false,
            'target_body_ids': ['boss-1', 'boss-2#0'],
          });
        }),
      );

      final feature = await client.createExtrudeFeature(
        'part-1',
        sketchFeatureId: 'sketch-1',
        extrudeType: 'cut',
        startDistance: 0.0,
        endDistance: 10.0,
        targetBodyIds: ['boss-1', 'boss-2#0'],
      );

      expect(capturedBody['target_body_ids'], ['boss-1', 'boss-2#0']);
      expect(feature.targetBodyIds, ['boss-1', 'boss-2#0']);
    });

    test('updateExtrudeFeature omits target_body_ids when not supplied', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'extrude',
            'id': 'extrude-1',
            'sketch_feature_id': 'sketch-1',
            'extrude_type': 'boss',
            'start_distance': 0.0,
            'end_distance': 20.0,
            'locked': false,
            'target_body_ids': <String>[],
          }, status: 200);
        }),
      );

      await client.updateExtrudeFeature('part-1', 'extrude-1', endDistance: 20.0);

      expect(capturedBody.containsKey('target_body_ids'), isFalse);
    });

    test('updateExtrudeFeature sends an explicit empty list distinctly from omitting it',
        () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'extrude',
            'id': 'extrude-1',
            'sketch_feature_id': 'sketch-1',
            'extrude_type': 'boss',
            'start_distance': 0.0,
            'end_distance': 10.0,
            'locked': false,
            'target_body_ids': <String>[],
          }, status: 200);
        }),
      );

      await client.updateExtrudeFeature('part-1', 'extrude-1', targetBodyIds: const []);

      expect(capturedBody.containsKey('target_body_ids'), isTrue);
      expect(capturedBody['target_body_ids'], <String>[]);
    });

    test('updateExtrudeFeature sends explicit nulls for thickness/draft_angle only when asked',
        () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'extrude',
            'id': 'extrude-1',
            'sketch_feature_id': 'sketch-1',
            'extrude_type': 'boss',
            'start_distance': 0.0,
            'end_distance': 10.0,
            'locked': false,
            'draft_angle': 5.0,
            'draft_outward': false,
          }, status: 200);
        }),
      );

      await client.updateExtrudeFeature('part-1', 'extrude-1', endDistance: 10.0);
      expect(capturedBody.containsKey('thickness'), isFalse);
      expect(capturedBody.containsKey('draft_angle'), isFalse);

      final feature = await client.updateExtrudeFeature('part-1', 'extrude-1',
          clearThickness: true, draftAngle: 5.0, clearDraftAngle: true, draftOutward: false);
      expect(capturedBody.containsKey('thickness'), isTrue);
      expect(capturedBody['thickness'], isNull);
      expect(capturedBody['draft_angle'], 5.0);
      expect(capturedBody['draft_outward'], isFalse);
      expect(feature.draftAngle, 5.0);
      expect(feature.draftOutward, isFalse);
    });
  });

  group('SubShapeRefDto / SketchEntityRefDto round-trip', () {
    test('SubShapeRefDto toJson/fromJson round-trips exactly', () {
      const ref = SubShapeRefDto(bodyId: 'body-1', shapeType: 'face', index: 3);
      final roundTripped = SubShapeRefDto.fromJson(ref.toJson());
      expect(roundTripped.bodyId, ref.bodyId);
      expect(roundTripped.shapeType, ref.shapeType);
      expect(roundTripped.index, ref.index);
    });

    test('SketchEntityRefDto toJson/fromJson round-trips exactly', () {
      const ref = SketchEntityRefDto(sketchId: 'sketch-1', entityType: 'line', entityId: 'line-1');
      final roundTripped = SketchEntityRefDto.fromJson(ref.toJson());
      expect(roundTripped.sketchId, ref.sketchId);
      expect(roundTripped.entityType, ref.entityType);
      expect(roundTripped.entityId, ref.entityId);
    });

    test('C4: PointRefDto toJson/fromJson round-trips a vertexRef entry', () {
      const ref = PointRefDto(
        vertexRef: SubShapeRefDto(bodyId: 'body-1', shapeType: 'vertex', index: 2),
      );
      final roundTripped = PointRefDto.fromJson(ref.toJson());
      expect(roundTripped.vertexRef?.bodyId, 'body-1');
      expect(roundTripped.vertexRef?.index, 2);
      expect(roundTripped.sketchPointRef, isNull);
      expect(ref.toJson().containsKey('sketch_point_ref'), isFalse);
    });

    test('C4: PointRefDto toJson/fromJson round-trips a sketchPointRef entry', () {
      const ref = PointRefDto(
        sketchPointRef: SketchEntityRefDto(sketchId: 'sketch-1', entityType: 'point', entityId: 'point-1'),
      );
      final roundTripped = PointRefDto.fromJson(ref.toJson());
      expect(roundTripped.sketchPointRef?.entityId, 'point-1');
      expect(roundTripped.vertexRef, isNull);
      expect(ref.toJson().containsKey('vertex_ref'), isFalse);
    });

    test('C5: PlaneRefDto toJson/fromJson round-trips a faceRef entry', () {
      const ref = PlaneRefDto(
        faceRef: SubShapeRefDto(bodyId: 'body-1', shapeType: 'face', index: 2),
      );
      final roundTripped = PlaneRefDto.fromJson(ref.toJson());
      expect(roundTripped.faceRef?.bodyId, 'body-1');
      expect(roundTripped.faceRef?.index, 2);
      expect(roundTripped.fixedPlane, isNull);
      expect(roundTripped.planeFeatureId, isNull);
      expect(ref.toJson().containsKey('fixed_plane'), isFalse);
      expect(ref.toJson().containsKey('plane_feature_id'), isFalse);
    });

    test('C5: PlaneRefDto toJson/fromJson round-trips a fixedPlane entry', () {
      const ref = PlaneRefDto(fixedPlane: 'XY');
      final roundTripped = PlaneRefDto.fromJson(ref.toJson());
      expect(roundTripped.fixedPlane, 'XY');
      expect(roundTripped.faceRef, isNull);
      expect(roundTripped.planeFeatureId, isNull);
      expect(ref.toJson().containsKey('face_ref'), isFalse);
      expect(ref.toJson().containsKey('plane_feature_id'), isFalse);
    });

    test('C5: PlaneRefDto toJson/fromJson round-trips a planeFeatureId entry', () {
      const ref = PlaneRefDto(planeFeatureId: 'plane-1');
      final roundTripped = PlaneRefDto.fromJson(ref.toJson());
      expect(roundTripped.planeFeatureId, 'plane-1');
      expect(roundTripped.faceRef, isNull);
      expect(roundTripped.fixedPlane, isNull);
      expect(ref.toJson().containsKey('face_ref'), isFalse);
      expect(ref.toJson().containsKey('fixed_plane'), isFalse);
    });
  });

  group('FeatureDto.fromJson for a curve Feature', () {
    test('a helix whose axis_ref is a plane ref parses (it is not a Revolve line ref)', () {
      final dto = FeatureDto.fromJson({
        'type': 'curve',
        'id': 'curve-1',
        'locked': false,
        'produces': 'curve',
        'curve_type': 'helix',
        'axis_ref': {'fixed_plane': 'XY'},
        'radius': 5.0,
        'segments': [
          {'pitch': 2.0, 'turns': 3.0},
        ],
        'right_handed': true,
      });

      expect(dto.curveType, 'helix');
      expect(dto.axisRef, isNull);
      expect(dto.radius, 5.0);
    });
  });

  group('FeatureDto.fromJson for a create_plane Feature', () {
    test('parses an offset_face Feature with resolved origin/normal', () {
      final dto = FeatureDto.fromJson({
        'type': 'create_plane',
        'id': 'plane-1',
        'locked': false,
        'produces': 'plane',
        'plane_type': 'offset_face',
        'face_refs': [
          {
            'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 2},
          },
        ],
        'offset': 5.0,
        'origin': [1.0, 2.0, 3.0],
        'normal': [0.0, 0.0, 1.0],
        'x_axis': [1.0, 0.0, 0.0],
        'y_axis': [0.0, 1.0, 0.0],
      });

      expect(dto.type, 'create_plane');
      expect(dto.planeType, 'offset_face');
      expect(dto.faceRefs.single.faceRef?.bodyId, 'body-1');
      expect(dto.faceRefs.single.faceRef?.index, 2);
      expect(dto.offset, 5.0);
      expect(dto.lineRef, isNull);
      expect(dto.pointRef, isNull);
      expect(dto.origin, [1.0, 2.0, 3.0]);
      expect(dto.normal, [0.0, 0.0, 1.0]);
      expect(dto.xAxis, [1.0, 0.0, 0.0]);
      expect(dto.yAxis, [0.0, 1.0, 0.0]);
    });

    test('parses a midplane Feature with two face_refs entries', () {
      final dto = FeatureDto.fromJson({
        'type': 'create_plane',
        'id': 'plane-4',
        'locked': false,
        'produces': 'plane',
        'plane_type': 'midplane',
        'face_refs': [
          {
            'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 0},
          },
          {
            'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 3},
          },
        ],
        'origin': [0.0, 0.0, 5.0],
        'normal': [0.0, 0.0, 1.0],
      });

      expect(dto.planeType, 'midplane');
      expect(dto.faceRefs, hasLength(2));
      expect(dto.faceRefs[0].faceRef?.index, 0);
      expect(dto.faceRefs[1].faceRef?.index, 3);
      expect(dto.offset, isNull);
    });

    test('parses a normal_to_line_at_point Feature', () {
      final dto = FeatureDto.fromJson({
        'type': 'create_plane',
        'id': 'plane-2',
        'locked': false,
        'produces': 'plane',
        'plane_type': 'normal_to_line_at_point',
        'line_ref': {'sketch_id': 'sketch-1', 'entity_type': 'line', 'entity_id': 'line-1'},
        'point_ref': {'sketch_id': 'sketch-1', 'entity_type': 'point', 'entity_id': 'point-1'},
        'origin': [0.0, 0.0, 0.0],
        'normal': [1.0, 0.0, 0.0],
      });

      expect(dto.planeType, 'normal_to_line_at_point');
      expect(dto.faceRefs, isEmpty);
      expect(dto.offset, isNull);
      expect(dto.lineRef?.entityId, 'line-1');
      expect(dto.pointRef?.entityId, 'point-1');
    });

    test('C4: parses a normal_to_edge_through_vertex Feature', () {
      final dto = FeatureDto.fromJson({
        'type': 'create_plane',
        'id': 'plane-6',
        'locked': false,
        'produces': 'plane',
        'plane_type': 'normal_to_edge_through_vertex',
        'edge_ref': {'body_id': 'body-1', 'shape_type': 'edge', 'index': 4},
        'vertex_ref': {'body_id': 'body-1', 'shape_type': 'vertex', 'index': 0},
        'origin': [0.0, 0.0, 0.0],
        'normal': [1.0, 0.0, 0.0],
      });

      expect(dto.planeType, 'normal_to_edge_through_vertex');
      expect(dto.edgeRef?.index, 4);
      expect(dto.vertexRef?.index, 0);
      expect(dto.pointRefs, isEmpty);
    });

    test('C4: parses a parallel_to_face_through_vertex Feature', () {
      final dto = FeatureDto.fromJson({
        'type': 'create_plane',
        'id': 'plane-7',
        'locked': false,
        'produces': 'plane',
        'plane_type': 'parallel_to_face_through_vertex',
        'face_refs': [
          {
            'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 2},
          },
        ],
        'vertex_ref': {'body_id': 'body-1', 'shape_type': 'vertex', 'index': 1},
        'origin': [1.0, 1.0, 1.0],
        'normal': [0.0, 0.0, 1.0],
      });

      expect(dto.planeType, 'parallel_to_face_through_vertex');
      expect(dto.faceRefs.single.faceRef?.index, 2);
      expect(dto.vertexRef?.index, 1);
    });

    test('C4: parses a three_points Feature mixing a vertexRef and sketchPointRefs', () {
      final dto = FeatureDto.fromJson({
        'type': 'create_plane',
        'id': 'plane-8',
        'locked': false,
        'produces': 'plane',
        'plane_type': 'three_points',
        'point_refs': [
          {
            'vertex_ref': {'body_id': 'body-1', 'shape_type': 'vertex', 'index': 0},
          },
          {
            'sketch_point_ref': {'sketch_id': 'sketch-1', 'entity_type': 'point', 'entity_id': 'point-1'},
          },
          {
            'sketch_point_ref': {'sketch_id': 'sketch-1', 'entity_type': 'point', 'entity_id': 'point-2'},
          },
        ],
        'origin': [0.0, 0.0, 0.0],
        'normal': [0.0, 0.0, 1.0],
      });

      expect(dto.planeType, 'three_points');
      expect(dto.pointRefs, hasLength(3));
      expect(dto.pointRefs[0].vertexRef?.index, 0);
      expect(dto.pointRefs[1].sketchPointRef?.entityId, 'point-1');
      expect(dto.pointRefs[2].sketchPointRef?.entityId, 'point-2');
    });

    test('a Feature whose Plane could not be resolved has null origin/normal', () {
      final dto = FeatureDto.fromJson({
        'type': 'create_plane',
        'id': 'plane-3',
        'locked': false,
        'produces': 'plane',
        'plane_type': 'offset_face',
        'face_refs': [{'body_id': 'gone', 'shape_type': 'face', 'index': 0}],
        'offset': 1.0,
        'origin': null,
        'normal': null,
      });

      expect(dto.origin, isNull);
      expect(dto.normal, isNull);
    });
  });

  group('Prompt D: FeatureDto.fromJson for a fillet Feature', () {
    test('parses edge_refs and radius', () {
      final dto = FeatureDto.fromJson({
        'type': 'fillet',
        'id': 'fillet-1',
        'locked': false,
        'produces': 'body',
        'edge_refs': [
          {'body_id': 'body-1', 'shape_type': 'edge', 'index': 0},
          {'body_id': 'body-1', 'shape_type': 'edge', 'index': 3},
        ],
        'radius': 2.0,
      });

      expect(dto.type, 'fillet');
      expect(dto.edgeRefs, hasLength(2));
      expect(dto.edgeRefs[0].bodyId, 'body-1');
      expect(dto.edgeRefs[0].index, 0);
      expect(dto.edgeRefs[1].index, 3);
      expect(dto.radius, 2.0);
      expect(dto.produces, 'body');
    });

    test('defaults edgeRefs to empty and radius to null when omitted', () {
      final dto = FeatureDto.fromJson({
        'type': 'extrude',
        'id': 'ef-1',
        'locked': false,
        'produces': 'body',
        'sketch_feature_id': 'sf-1',
        'extrude_type': 'boss',
        'start_distance': 0.0,
        'end_distance': 10.0,
      });

      expect(dto.edgeRefs, isEmpty);
      expect(dto.radius, isNull);
    });
  });

  group('Prompt D: DocumentApiClient createFilletFeature/updateFilletFeature', () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    test('createFilletFeature sends edge_refs and radius', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'fillet',
            'id': 'fillet-1',
            'locked': false,
            'produces': 'body',
            'edge_refs': [
              {'body_id': 'body-1', 'shape_type': 'edge', 'index': 0},
            ],
            'radius': 1.5,
          });
        }),
      );

      final feature = await client.createFilletFeature(
        'part-1',
        edgeRefs: const [SubShapeRefDto(bodyId: 'body-1', shapeType: 'edge', index: 0)],
        radius: 1.5,
      );

      expect(capturedBody['edge_refs'], [
        {'body_id': 'body-1', 'shape_type': 'edge', 'index': 0},
      ]);
      expect(capturedBody['radius'], 1.5);
      expect(feature.radius, 1.5);
      expect(feature.edgeRefs.single.bodyId, 'body-1');
    });

    test('updateFilletFeature only sends the fields supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'fillet',
            'id': 'fillet-1',
            'locked': false,
            'produces': 'body',
            'edge_refs': [
              {'body_id': 'body-1', 'shape_type': 'edge', 'index': 0},
            ],
            'radius': 3.0,
          }, status: 200);
        }),
      );

      await client.updateFilletFeature('part-1', 'fillet-1', radius: 3.0);

      expect(capturedBody, {'radius': 3.0});
    });

    test('updateFilletFeature sends edge_refs when supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'fillet',
            'id': 'fillet-1',
            'locked': false,
            'produces': 'body',
            'edge_refs': [
              {'body_id': 'body-1', 'shape_type': 'edge', 'index': 1},
            ],
            'radius': 1.0,
          }, status: 200);
        }),
      );

      await client.updateFilletFeature(
        'part-1',
        'fillet-1',
        edgeRefs: const [SubShapeRefDto(bodyId: 'body-1', shapeType: 'edge', index: 1)],
      );

      expect(capturedBody, {
        'edge_refs': [
          {'body_id': 'body-1', 'shape_type': 'edge', 'index': 1},
        ],
      });
    });
  });

  group('Prompt E: FeatureDto.fromJson for a chamfer Feature', () {
    test('parses edge_refs and distance', () {
      final dto = FeatureDto.fromJson({
        'type': 'chamfer',
        'id': 'chamfer-1',
        'locked': false,
        'produces': 'body',
        'edge_refs': [
          {'body_id': 'body-1', 'shape_type': 'edge', 'index': 0},
          {'body_id': 'body-1', 'shape_type': 'edge', 'index': 3},
        ],
        'distance': 2.0,
      });

      expect(dto.type, 'chamfer');
      expect(dto.edgeRefs, hasLength(2));
      expect(dto.edgeRefs[0].bodyId, 'body-1');
      expect(dto.edgeRefs[0].index, 0);
      expect(dto.edgeRefs[1].index, 3);
      expect(dto.distance, 2.0);
      expect(dto.produces, 'body');
    });

    test('defaults edgeRefs to empty and distance to null when omitted', () {
      final dto = FeatureDto.fromJson({
        'type': 'extrude',
        'id': 'ef-1',
        'locked': false,
        'produces': 'body',
        'sketch_feature_id': 'sf-1',
        'extrude_type': 'boss',
        'start_distance': 0.0,
        'end_distance': 10.0,
      });

      expect(dto.edgeRefs, isEmpty);
      expect(dto.distance, isNull);
    });
  });

  group('Shell: DocumentApiClient createShellFeature/updateShellFeature', () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    Map<String, dynamic> shellJson({double thickness = 2.0, String direction = 'inward'}) => {
          'type': 'shell',
          'id': 'shell-1',
          'locked': false,
          'produces': 'body',
          'body_id': 'body-1',
          'faces_to_remove': [
            {'body_id': 'body-1', 'shape_type': 'face', 'index': 5},
          ],
          'thickness': thickness,
          'thickness_direction': direction,
        };

    test('createShellFeature posts to shell-features and parses the response', () async {
      late http.Request captured;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          captured = request;
          return jsonResponse(shellJson());
        }),
      );

      final feature = await client.createShellFeature(
        'part-1',
        bodyId: 'body-1',
        facesToRemove: const [SubShapeRefDto(bodyId: 'body-1', shapeType: 'face', index: 5)],
        thickness: 2.0,
        thicknessDirection: 'inward',
      );

      expect(captured.method, 'POST');
      expect(captured.url.path, endsWith('/document/parts/part-1/shell-features'));
      expect(jsonDecode(captured.body), {
        'body_id': 'body-1',
        'faces_to_remove': [
          {'body_id': 'body-1', 'shape_type': 'face', 'index': 5},
        ],
        'thickness': 2.0,
        'thickness_direction': 'inward',
      });
      expect(feature.type, 'shell');
      expect(feature.bodyId, 'body-1');
      expect(feature.facesToRemove.single.index, 5);
      expect(feature.thickness, 2.0);
      expect(feature.thicknessDirection, 'inward');
    });

    test('updateShellFeature only sends the fields supplied', () async {
      late http.Request captured;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          captured = request;
          return jsonResponse(shellJson(thickness: 3.0, direction: 'symmetric'), status: 200);
        }),
      );

      await client.updateShellFeature('part-1', 'shell-1', thickness: 3.0, thicknessDirection: 'symmetric');

      expect(captured.method, 'PATCH');
      expect(captured.url.path, endsWith('/document/parts/part-1/shell-features/shell-1'));
      expect(jsonDecode(captured.body), {'thickness': 3.0, 'thickness_direction': 'symmetric'});
    });
  });

  group('Feature 3: chamfer edge_options (angle + flip)', () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    Map<String, dynamic> chamferJson({Map<String, dynamic>? edgeOptions}) => {
          'type': 'chamfer',
          'id': 'chamfer-1',
          'locked': false,
          'produces': 'body',
          'edge_refs': [
            {'body_id': 'body-1', 'shape_type': 'edge', 'index': 0},
          ],
          'distance': 1.0,
          if (edgeOptions != null) 'edge_options': edgeOptions,
        };

    test('FeatureDto.fromJson parses string-keyed edge_options', () {
      final dto = FeatureDto.fromJson(chamferJson(edgeOptions: {
        '0': {
          'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 2},
          'angle': 30.0,
          'flip': true,
        },
      }));
      final opts = dto.edgeOptions[0]!;
      expect(opts.angle, 30.0);
      expect(opts.flip, isTrue);
      expect(opts.faceRef!.index, 2);
    });

    test('FeatureDto.fromJson defaults edgeOptions to empty', () {
      expect(FeatureDto.fromJson(chamferJson()).edgeOptions, isEmpty);
    });

    test('createChamferFeature omits edge_options when empty and sends them when set', () async {
      final bodies = <Map<String, dynamic>>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          return jsonResponse(chamferJson());
        }),
      );
      const refs = [SubShapeRefDto(bodyId: 'body-1', shapeType: 'edge', index: 0)];

      await client.createChamferFeature('part-1', edgeRefs: refs, distance: 1.0);
      await client.createChamferFeature('part-1',
          edgeRefs: refs,
          distance: 1.0,
          edgeOptions: const {0: ChamferEdgeOptionsDto(angle: 30.0, flip: true)});

      expect(bodies[0].containsKey('edge_options'), isFalse);
      expect(bodies[1]['edge_options'], {
        '0': {'angle': 30.0, 'flip': true},
      });
    });

    test('updateChamferFeature sends an empty edge_options map to clear', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse(chamferJson(), status: 200);
        }),
      );

      await client.updateChamferFeature('part-1', 'chamfer-1', edgeOptions: const {});

      expect(capturedBody, {'edge_options': <String, dynamic>{}});
    });
  });

  group('Prompt E: DocumentApiClient createChamferFeature/updateChamferFeature', () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    test('createChamferFeature sends edge_refs and distance', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'chamfer',
            'id': 'chamfer-1',
            'locked': false,
            'produces': 'body',
            'edge_refs': [
              {'body_id': 'body-1', 'shape_type': 'edge', 'index': 0},
            ],
            'distance': 1.5,
          });
        }),
      );

      final feature = await client.createChamferFeature(
        'part-1',
        edgeRefs: const [SubShapeRefDto(bodyId: 'body-1', shapeType: 'edge', index: 0)],
        distance: 1.5,
      );

      expect(capturedBody['edge_refs'], [
        {'body_id': 'body-1', 'shape_type': 'edge', 'index': 0},
      ]);
      expect(capturedBody['distance'], 1.5);
      expect(feature.distance, 1.5);
      expect(feature.edgeRefs.single.bodyId, 'body-1');
    });

    test('updateChamferFeature only sends the fields supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'chamfer',
            'id': 'chamfer-1',
            'locked': false,
            'produces': 'body',
            'edge_refs': [
              {'body_id': 'body-1', 'shape_type': 'edge', 'index': 0},
            ],
            'distance': 3.0,
          }, status: 200);
        }),
      );

      await client.updateChamferFeature('part-1', 'chamfer-1', distance: 3.0);

      expect(capturedBody, {'distance': 3.0});
    });

    test('updateChamferFeature sends edge_refs when supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'chamfer',
            'id': 'chamfer-1',
            'locked': false,
            'produces': 'body',
            'edge_refs': [
              {'body_id': 'body-1', 'shape_type': 'edge', 'index': 1},
            ],
            'distance': 1.0,
          }, status: 200);
        }),
      );

      await client.updateChamferFeature(
        'part-1',
        'chamfer-1',
        edgeRefs: const [SubShapeRefDto(bodyId: 'body-1', shapeType: 'edge', index: 1)],
      );

      expect(capturedBody, {
        'edge_refs': [
          {'body_id': 'body-1', 'shape_type': 'edge', 'index': 1},
        ],
      });
    });
  });

  group('Pattern/Mirror scoping Phase 1: FeatureDto.fromJson for a mirror Feature', () {
    test('parses source_body_ids and mirror_plane', () {
      final dto = FeatureDto.fromJson({
        'type': 'mirror',
        'id': 'mirror-1',
        'locked': false,
        'produces': 'body',
        'source_body_ids': ['body-1'],
        'mirror_plane': {'face_ref': null, 'fixed_plane': 'YZ', 'plane_feature_id': null},
      });

      expect(dto.type, 'mirror');
      expect(dto.sourceBodyIds, ['body-1']);
      expect(dto.mirrorPlane?.fixedPlane, 'YZ');
      expect(dto.produces, 'body');
    });

    test('defaults sourceBodyIds to empty and mirrorPlane to null when omitted', () {
      final dto = FeatureDto.fromJson({
        'type': 'extrude',
        'id': 'ef-1',
        'locked': false,
        'produces': 'body',
        'sketch_feature_id': 'sf-1',
        'extrude_type': 'boss',
        'start_distance': 0.0,
        'end_distance': 10.0,
      });

      expect(dto.sourceBodyIds, isEmpty);
      expect(dto.mirrorPlane, isNull);
    });
  });

  group('Pattern/Mirror scoping Phase 1: DocumentApiClient createMirrorFeature/updateMirrorFeature', () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    test('createMirrorFeature sends source_body_ids and mirror_plane', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'mirror',
            'id': 'mirror-1',
            'locked': false,
            'produces': 'body',
            'source_body_ids': ['body-1'],
            'mirror_plane': {'face_ref': null, 'fixed_plane': 'YZ', 'plane_feature_id': null},
          });
        }),
      );

      final feature = await client.createMirrorFeature(
        'part-1',
        sourceBodyIds: const ['body-1'],
        mirrorPlane: const PlaneRefDto(fixedPlane: 'YZ'),
      );

      expect(capturedBody['source_body_ids'], ['body-1']);
      expect(capturedBody['mirror_plane'], {'fixed_plane': 'YZ'});
      expect(feature.sourceBodyIds, ['body-1']);
      expect(feature.mirrorPlane?.fixedPlane, 'YZ');
    });

    test('updateMirrorFeature only sends the fields supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'mirror',
            'id': 'mirror-1',
            'locked': false,
            'produces': 'body',
            'source_body_ids': ['body-1'],
            'mirror_plane': {'face_ref': null, 'fixed_plane': 'XZ', 'plane_feature_id': null},
          }, status: 200);
        }),
      );

      await client.updateMirrorFeature(
        'part-1',
        'mirror-1',
        mirrorPlane: const PlaneRefDto(fixedPlane: 'XZ'),
      );

      expect(capturedBody, {
        'mirror_plane': {'fixed_plane': 'XZ'},
      });
    });

    test('updateMirrorFeature sends source_body_ids when supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'mirror',
            'id': 'mirror-1',
            'locked': false,
            'produces': 'body',
            'source_body_ids': ['body-2'],
            'mirror_plane': {'face_ref': null, 'fixed_plane': 'YZ', 'plane_feature_id': null},
          }, status: 200);
        }),
      );

      await client.updateMirrorFeature('part-1', 'mirror-1', sourceBodyIds: const ['body-2']);

      expect(capturedBody, {
        'source_body_ids': ['body-2'],
      });
    });
  });

  group('Boolean family, first entry: FeatureDto.fromJson for a merge Feature', () {
    test('parses body_ids', () {
      final dto = FeatureDto.fromJson({
        'type': 'merge',
        'id': 'merge-1',
        'locked': false,
        'produces': 'body',
        'body_ids': ['body-1', 'body-2'],
      });

      expect(dto.type, 'merge');
      expect(dto.bodyIds, ['body-1', 'body-2']);
      expect(dto.produces, 'body');
    });

    test('defaults bodyIds to empty when omitted', () {
      final dto = FeatureDto.fromJson({
        'type': 'extrude',
        'id': 'ef-1',
        'locked': false,
        'produces': 'body',
        'sketch_feature_id': 'sf-1',
        'extrude_type': 'boss',
        'start_distance': 0.0,
        'end_distance': 10.0,
      });

      expect(dto.bodyIds, isEmpty);
    });
  });

  group('Boolean family, first entry: DocumentApiClient createMergeFeature/updateMergeFeature', () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    test('createMergeFeature sends body_ids', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'merge',
            'id': 'merge-1',
            'locked': false,
            'produces': 'body',
            'body_ids': ['body-1', 'body-2'],
          });
        }),
      );

      final feature = await client.createMergeFeature('part-1', bodyIds: const ['body-1', 'body-2']);

      expect(capturedBody, {
        'body_ids': ['body-1', 'body-2'],
      });
      expect(feature.bodyIds, ['body-1', 'body-2']);
    });

    test('updateMergeFeature only sends body_ids when supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'merge',
            'id': 'merge-1',
            'locked': false,
            'produces': 'body',
            'body_ids': ['body-1', 'body-3'],
          }, status: 200);
        }),
      );

      await client.updateMergeFeature('part-1', 'merge-1', bodyIds: const ['body-1', 'body-3']);

      expect(capturedBody, {
        'body_ids': ['body-1', 'body-3'],
      });
    });

    test('updateMergeFeature sends an empty body when nothing supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'merge',
            'id': 'merge-1',
            'locked': false,
            'produces': 'body',
            'body_ids': ['body-1', 'body-2'],
          }, status: 200);
        }),
      );

      await client.updateMergeFeature('part-1', 'merge-1');

      expect(capturedBody, <String, dynamic>{});
    });
  });

  group('Boolean family, Subtract/Common: FeatureDto.fromJson for a boolean Feature', () {
    test('parses operation/target_body_ids/tool_body_ids/consume_tool_bodies', () {
      final dto = FeatureDto.fromJson({
        'type': 'boolean',
        'id': 'bool-1',
        'locked': false,
        'produces': 'body',
        'operation': 'subtract',
        'target_body_ids': ['body-1'],
        'tool_body_ids': ['body-2'],
        'consume_tool_bodies': false,
      });

      expect(dto.type, 'boolean');
      expect(dto.operation, 'subtract');
      expect(dto.targetBodyIds, ['body-1']);
      expect(dto.toolBodyIds, ['body-2']);
      expect(dto.consumeToolBodies, false);
    });

    test('defaults consumeToolBodies to true and toolBodyIds to empty when omitted', () {
      final dto = FeatureDto.fromJson({
        'type': 'extrude',
        'id': 'ef-1',
        'locked': false,
        'produces': 'body',
        'sketch_feature_id': 'sf-1',
        'extrude_type': 'boss',
        'start_distance': 0.0,
        'end_distance': 10.0,
      });

      expect(dto.operation, isNull);
      expect(dto.toolBodyIds, isEmpty);
      expect(dto.consumeToolBodies, true);
    });
  });

  group('Boolean family, Subtract/Common: DocumentApiClient createBooleanFeature/updateBooleanFeature',
      () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    test('createBooleanFeature sends operation/target_body_ids/tool_body_ids/consume_tool_bodies', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'boolean',
            'id': 'bool-1',
            'locked': false,
            'produces': 'body',
            'operation': 'common',
            'target_body_ids': ['body-1'],
            'tool_body_ids': ['body-2'],
            'consume_tool_bodies': true,
          });
        }),
      );

      final feature = await client.createBooleanFeature(
        'part-1',
        operation: BooleanOperation.common,
        targetBodyIds: const ['body-1'],
        toolBodyIds: const ['body-2'],
      );

      expect(capturedBody, {
        'operation': 'common',
        'target_body_ids': ['body-1'],
        'tool_body_ids': ['body-2'],
        'consume_tool_bodies': true,
      });
      expect(feature.operation, 'common');
      expect(feature.targetBodyIds, ['body-1']);
      expect(feature.toolBodyIds, ['body-2']);
    });

    test('updateBooleanFeature only sends supplied fields', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'boolean',
            'id': 'bool-1',
            'locked': false,
            'produces': 'body',
            'operation': 'subtract',
            'target_body_ids': ['body-1'],
            'tool_body_ids': ['body-3'],
            'consume_tool_bodies': false,
          }, status: 200);
        }),
      );

      await client.updateBooleanFeature('part-1', 'bool-1', toolBodyIds: const ['body-3']);

      expect(capturedBody, {
        'tool_body_ids': ['body-3'],
      });
    });

    test('updateBooleanFeature sends an empty body when nothing supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'boolean',
            'id': 'bool-1',
            'locked': false,
            'produces': 'body',
            'operation': 'subtract',
            'target_body_ids': ['body-1'],
            'tool_body_ids': ['body-2'],
            'consume_tool_bodies': true,
          }, status: 200);
        }),
      );

      await client.updateBooleanFeature('part-1', 'bool-1');

      expect(capturedBody, <String, dynamic>{});
    });
  });

  group('DocumentApiClient createCreatePlaneFeature/updateCreatePlaneFeature', () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    test('createCreatePlaneFeature sends only the offset_face fields', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'create_plane',
            'id': 'plane-1',
            'locked': false,
            'produces': 'plane',
            'plane_type': 'offset_face',
            'face_refs': [{'body_id': 'body-1', 'shape_type': 'face', 'index': 0}],
            'offset': 5.0,
            'origin': [0.0, 0.0, 5.0],
            'normal': [0.0, 0.0, 1.0],
          });
        }),
      );

      final feature = await client.createCreatePlaneFeature(
        'part-1',
        planeType: 'offset_face',
        faceRefs: const [
          PlaneRefDto(faceRef: SubShapeRefDto(bodyId: 'body-1', shapeType: 'face', index: 0)),
        ],
        offset: 5.0,
      );

      expect(capturedBody['plane_type'], 'offset_face');
      expect(capturedBody['face_refs'], [
        {
          'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 0},
        },
      ]);
      expect(capturedBody['offset'], 5.0);
      expect(capturedBody.containsKey('line_ref'), isFalse);
      expect(capturedBody.containsKey('point_ref'), isFalse);
      expect(feature.origin, [0.0, 0.0, 5.0]);
    });

    test('createCreatePlaneFeature sends only the normal_to_line_at_point fields', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'create_plane',
            'id': 'plane-2',
            'locked': false,
            'produces': 'plane',
            'plane_type': 'normal_to_line_at_point',
            'line_ref': {'sketch_id': 'sketch-1', 'entity_type': 'line', 'entity_id': 'line-1'},
            'point_ref': {'sketch_id': 'sketch-1', 'entity_type': 'point', 'entity_id': 'point-1'},
            'origin': [0.0, 0.0, 0.0],
            'normal': [1.0, 0.0, 0.0],
          });
        }),
      );

      await client.createCreatePlaneFeature(
        'part-1',
        planeType: 'normal_to_line_at_point',
        lineRef: const SketchEntityRefDto(sketchId: 'sketch-1', entityType: 'line', entityId: 'line-1'),
        pointRef: const SketchEntityRefDto(sketchId: 'sketch-1', entityType: 'point', entityId: 'point-1'),
      );

      expect(capturedBody['plane_type'], 'normal_to_line_at_point');
      expect(capturedBody.containsKey('face_refs'), isFalse);
      expect(capturedBody.containsKey('offset'), isFalse);
      expect(capturedBody['line_ref'], {'sketch_id': 'sketch-1', 'entity_type': 'line', 'entity_id': 'line-1'});
    });

    test('updateCreatePlaneFeature only sends the fields supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'create_plane',
            'id': 'plane-1',
            'locked': false,
            'produces': 'plane',
            'plane_type': 'offset_face',
            'face_refs': [
              {
                'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 0},
              },
            ],
            'offset': 20.0,
            'origin': [0.0, 0.0, 20.0],
            'normal': [0.0, 0.0, 1.0],
          }, status: 200);
        }),
      );

      await client.updateCreatePlaneFeature('part-1', 'plane-1', offset: 20.0);

      expect(capturedBody, {'offset': 20.0});
    });

    test('updateCreatePlaneFeature sends a size alone, or asks for one, and reads the answer', () async {
      final bodies = <Map<String, dynamic>>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          return jsonResponse({
            'type': 'create_plane',
            'id': 'plane-1',
            'locked': false,
            'produces': 'plane',
            'extent': [-1, -2.5, 3, 4],
          }, status: 200);
        }),
      );
      final answer = await client.updateCreatePlaneFeature('part-1', 'plane-1', extent: [-1, -2.5, 3, 4]);
      await client.updateCreatePlaneFeature('part-1', 'plane-1', fitExtent: true);
      expect(bodies, [
        {
          'extent': [-1, -2.5, 3, 4],
        },
        {'fit_extent': true},
      ]);
      expect(answer.extent, [-1.0, -2.5, 3.0, 4.0]);
    });

    test('createCreatePlaneFeature sends both face_refs entries for midplane', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'create_plane',
            'id': 'plane-5',
            'locked': false,
            'produces': 'plane',
            'plane_type': 'midplane',
            'face_refs': [
              {
                'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 0},
              },
              {
                'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 3},
              },
            ],
            'origin': [0.0, 0.0, 5.0],
            'normal': [0.0, 0.0, 1.0],
          });
        }),
      );

      await client.createCreatePlaneFeature(
        'part-1',
        planeType: 'midplane',
        faceRefs: const [
          PlaneRefDto(faceRef: SubShapeRefDto(bodyId: 'body-1', shapeType: 'face', index: 0)),
          PlaneRefDto(faceRef: SubShapeRefDto(bodyId: 'body-1', shapeType: 'face', index: 3)),
        ],
      );

      expect(capturedBody['plane_type'], 'midplane');
      expect(capturedBody['face_refs'], [
        {
          'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 0},
        },
        {
          'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 3},
        },
      ]);
      expect(capturedBody.containsKey('offset'), isFalse);
    });

    test('C4: createCreatePlaneFeature sends only the normal_to_edge_through_vertex fields', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'create_plane',
            'id': 'plane-6',
            'locked': false,
            'produces': 'plane',
            'plane_type': 'normal_to_edge_through_vertex',
            'edge_ref': {'body_id': 'body-1', 'shape_type': 'edge', 'index': 4},
            'vertex_ref': {'body_id': 'body-1', 'shape_type': 'vertex', 'index': 0},
            'origin': [0.0, 0.0, 0.0],
            'normal': [1.0, 0.0, 0.0],
          });
        }),
      );

      await client.createCreatePlaneFeature(
        'part-1',
        planeType: 'normal_to_edge_through_vertex',
        edgeRef: const SubShapeRefDto(bodyId: 'body-1', shapeType: 'edge', index: 4),
        vertexRef: const SubShapeRefDto(bodyId: 'body-1', shapeType: 'vertex', index: 0),
      );

      expect(capturedBody['plane_type'], 'normal_to_edge_through_vertex');
      expect(capturedBody['edge_ref'], {'body_id': 'body-1', 'shape_type': 'edge', 'index': 4});
      expect(capturedBody['vertex_ref'], {'body_id': 'body-1', 'shape_type': 'vertex', 'index': 0});
      expect(capturedBody.containsKey('face_refs'), isFalse);
    });

    test('C4: createCreatePlaneFeature sends only the parallel_to_face_through_vertex fields', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'create_plane',
            'id': 'plane-7',
            'locked': false,
            'produces': 'plane',
            'plane_type': 'parallel_to_face_through_vertex',
            'face_refs': [
              {
                'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 2},
              },
            ],
            'vertex_ref': {'body_id': 'body-1', 'shape_type': 'vertex', 'index': 1},
            'origin': [1.0, 1.0, 1.0],
            'normal': [0.0, 0.0, 1.0],
          });
        }),
      );

      await client.createCreatePlaneFeature(
        'part-1',
        planeType: 'parallel_to_face_through_vertex',
        faceRefs: const [
          PlaneRefDto(faceRef: SubShapeRefDto(bodyId: 'body-1', shapeType: 'face', index: 2)),
        ],
        vertexRef: const SubShapeRefDto(bodyId: 'body-1', shapeType: 'vertex', index: 1),
      );

      expect(capturedBody['plane_type'], 'parallel_to_face_through_vertex');
      expect(capturedBody['face_refs'], [
        {
          'face_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 2},
        },
      ]);
      expect(capturedBody['vertex_ref'], {'body_id': 'body-1', 'shape_type': 'vertex', 'index': 1});
      expect(capturedBody.containsKey('edge_ref'), isFalse);
    });

    test('C4: createCreatePlaneFeature sends point_refs mixing vertexRef and sketchPointRef', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'create_plane',
            'id': 'plane-8',
            'locked': false,
            'produces': 'plane',
            'plane_type': 'three_points',
            'point_refs': [],
            'origin': [0.0, 0.0, 0.0],
            'normal': [0.0, 0.0, 1.0],
          });
        }),
      );

      await client.createCreatePlaneFeature(
        'part-1',
        planeType: 'three_points',
        pointRefs: const [
          PointRefDto(vertexRef: SubShapeRefDto(bodyId: 'body-1', shapeType: 'vertex', index: 0)),
          PointRefDto(
            sketchPointRef: SketchEntityRefDto(sketchId: 'sketch-1', entityType: 'point', entityId: 'point-1'),
          ),
          PointRefDto(
            sketchPointRef: SketchEntityRefDto(sketchId: 'sketch-1', entityType: 'point', entityId: 'point-2'),
          ),
        ],
      );

      expect(capturedBody['plane_type'], 'three_points');
      expect(capturedBody['point_refs'], [
        {
          'vertex_ref': {'body_id': 'body-1', 'shape_type': 'vertex', 'index': 0},
        },
        {
          'sketch_point_ref': {'sketch_id': 'sketch-1', 'entity_type': 'point', 'entity_id': 'point-1'},
        },
        {
          'sketch_point_ref': {'sketch_id': 'sketch-1', 'entity_type': 'point', 'entity_id': 'point-2'},
        },
      ]);
      expect(capturedBody.containsKey('face_refs'), isFalse);
    });

    test('C5: createCreatePlaneFeature sends a midplane mixing a fixedPlane and a planeFeatureId', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'create_plane',
            'id': 'plane-9',
            'locked': false,
            'produces': 'plane',
            'plane_type': 'midplane',
            'face_refs': [
              {'fixed_plane': 'XY'},
              {'plane_feature_id': 'plane-1'},
            ],
            'origin': [0.0, 0.0, 2.5],
            'normal': [0.0, 0.0, 1.0],
          });
        }),
      );

      final feature = await client.createCreatePlaneFeature(
        'part-1',
        planeType: 'midplane',
        faceRefs: const [PlaneRefDto(fixedPlane: 'XY'), PlaneRefDto(planeFeatureId: 'plane-1')],
      );

      expect(capturedBody['plane_type'], 'midplane');
      expect(capturedBody['face_refs'], [
        {'fixed_plane': 'XY'},
        {'plane_feature_id': 'plane-1'},
      ]);
      expect(feature.faceRefs[0].fixedPlane, 'XY');
      expect(feature.faceRefs[1].planeFeatureId, 'plane-1');
    });
  });

  group('DocumentApiClient createSketchFeature', () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    test('defaults to plane: XY when neither plane nor planeFeatureId is given', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'sketch',
            'id': 'sf-1',
            'sketch_id': 'sketch-1',
            'locked': false,
            'produces': 'sketch',
          });
        }),
      );

      await client.createSketchFeature('part-1');

      expect(capturedBody, {'plane': 'XY'});
    });

    test('sends plane_feature_id instead of plane when supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'sketch',
            'id': 'sf-2',
            'sketch_id': 'sketch-2',
            'locked': false,
            'produces': 'sketch',
            'plane_feature_id': 'plane-1',
          });
        }),
      );

      final feature =
          await client.createSketchFeature('part-1', plane: null, planeFeatureId: 'plane-1');

      expect(capturedBody, {'plane_feature_id': 'plane-1'});
      expect(feature.planeFeatureId, 'plane-1');
    });
  });

  group('Sketch origin (view-override plan, Item 3b)', () {
    http.Response jsonResponse(Object body, {int status = 200}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    const vertexOrigin = {
      'point_ref': {
        'vertex_ref': {'body_id': 'b1', 'shape_type': 'vertex', 'index': 3},
        'sketch_point_ref': null,
      },
      'circle_centre_ref': null,
    };

    test('a sketch row with an origin object and a resolved_origin parses; origin stays the Plane\'s list for a Plane', () {
      final sketch = FeatureDto.fromJson({
        'type': 'sketch',
        'id': 'sf-1',
        'sketch_id': 's1',
        'locked': false,
        'produces': 'sketch',
        'plane_feature_id': null,
        'origin': vertexOrigin,
        'resolved_origin': [10.0, 20, 30.5],
      });
      expect(sketch.sketchOrigin!.pointRef!.vertexRef!.index, 3);
      expect(sketch.sketchOrigin!.pointRef!.sketchPointRef, isNull);
      expect(sketch.sketchOrigin!.circleCentreRef, isNull);
      expect(sketch.resolvedSketchOrigin, [10.0, 20.0, 30.5]);
      expect(sketch.origin, isNull, reason: 'a Sketch\'s origin is not a Plane\'s resolved origin');

      final plane = FeatureDto.fromJson({
        'type': 'create_plane',
        'id': 'pl-1',
        'locked': false,
        'produces': 'plane',
        'origin': [1.0, 2.0, 3.0],
        'normal': [0.0, 0.0, 1.0],
      });
      expect(plane.origin, [1.0, 2.0, 3.0]);
      expect(plane.sketchOrigin, isNull);
    });

    test('a sketch row from a backend without the origin parses with none (null, or no key at all)', () {
      for (final extra in [<String, dynamic>{}, {'origin': null, 'resolved_origin': null}]) {
        final sketch = FeatureDto.fromJson({
          'type': 'sketch',
          'id': 'sf-1',
          'sketch_id': 's1',
          'locked': false,
          'produces': 'sketch',
          ...extra,
        });
        expect(sketch.sketchOrigin, isNull);
        expect(sketch.resolvedSketchOrigin, isNull);
      }
    });

    test('SketchOriginDto round-trips a vertex, a sketch point and a circle centre', () {
      for (final json in [
        vertexOrigin,
        {
          'point_ref': {
            'vertex_ref': null,
            'sketch_point_ref': {'sketch_id': 's0', 'entity_type': 'point', 'entity_id': 'p7'},
          },
          'circle_centre_ref': null,
        },
        {
          'point_ref': null,
          'circle_centre_ref': {'body_id': 'b1', 'shape_type': 'edge', 'index': 9},
        },
      ]) {
        final dto = SketchOriginDto.fromJson(json);
        final again = SketchOriginDto.fromJson(dto.toJson());
        expect(again.toJson(), dto.toJson());
      }
      expect(SketchOriginDto.fromJson(vertexOrigin).toJson(), {
        'point_ref': {'vertex_ref': {'body_id': 'b1', 'shape_type': 'vertex', 'index': 3}},
      });
    });

    test('createSketchFeature sends no origin by default (so older callers and DIDSA-VR are unchanged), auto, or an origin', () async {
      final bodies = <Map<String, dynamic>>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          return jsonResponse({'type': 'sketch', 'id': 'sf-1', 'sketch_id': 's1', 'locked': false, 'produces': 'sketch'}, status: 201);
        }),
      );
      await client.createSketchFeature('part-1');
      await client.createSketchFeature('part-1', plane: null, planeFeatureId: 'plane-1', origin: SketchOriginDto.auto);
      await client.createSketchFeature('part-1', origin: SketchOriginDto.fromJson(vertexOrigin));
      expect(bodies[0], {'plane': 'XY'});
      expect(bodies[1], {'plane_feature_id': 'plane-1', 'origin': 'auto'});
      expect(bodies[2]['origin'], {
        'point_ref': {'vertex_ref': {'body_id': 'b1', 'shape_type': 'vertex', 'index': 3}},
      });
    });

    test('updateSketchOrigin PATCHes .../sketch-origin with auto, an origin or null, and parses the row', () async {
      final requests = <http.Request>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          requests.add(request);
          return jsonResponse({
            'type': 'sketch',
            'id': 'sf-1',
            'sketch_id': 's1',
            'locked': false,
            'produces': 'sketch',
            'origin': vertexOrigin,
            'resolved_origin': [1.0, 2.0, 3.0],
          });
        }),
      );
      final a = await client.updateSketchOrigin('part-1', 'sf-1', SketchOriginDto.auto);
      await client.updateSketchOrigin('part-1', 'sf-1', SketchOriginDto.fromJson(vertexOrigin));
      await client.updateSketchOrigin('part-1', 'sf-1', null);
      expect(requests.every((r) => r.method == 'PATCH' && r.url.path == '/document/parts/part-1/features/sf-1/sketch-origin'), isTrue);
      expect(jsonDecode(requests[0].body), {'origin': 'auto'});
      expect((jsonDecode(requests[1].body) as Map)['origin'], isA<Map>());
      expect(jsonDecode(requests[2].body), {'origin': null});
      expect(a.resolvedSketchOrigin, [1.0, 2.0, 3.0]);
    });
  });

  group('Item 2 (2026-11-11 feedback): sketch alignment', () {
    test('updateSketchAlignment PATCHes .../sketch-alignment with a line, an edge or null, and the row carries the resolved frame', () async {
      final requests = <http.Request>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          requests.add(request);
          return http.Response(
              jsonEncode({
                'type': 'sketch',
                'id': 'sf-2',
                'sketch_id': 's2',
                'locked': false,
                'produces': 'sketch',
                'x_axis_ref': {'sketch_id': 's1', 'entity_type': 'line', 'entity_id': 'l1'},
                'resolved_frame_origin': [1.0, 2.0, 3.0],
                'resolved_x_axis': [0.8660254, 0.5, 0.0],
                'resolved_y_axis': [-0.5, 0.8660254, 0.0],
                'resolved_normal': [0.0, 0.0, 1.0],
                'aligned_x_axis': [0.8660254, 0.5, 0.0],
                'aligned_y_axis': [-0.5, 0.8660254, 0.0],
              }),
              200,
              headers: {'content-type': 'application/json'});
        }),
      );
      final line = await client.updateSketchAlignment('part-1', 'sf-2', PathRefDto.sketchEntity(sketchId: 's1', entityType: 'line', entityId: 'l1'));
      await client.updateSketchAlignment('part-1', 'sf-2', PathRefDto.edge(const SubShapeRefDto(bodyId: 'b', shapeType: 'edge', index: 4)));
      await client.updateSketchAlignment('part-1', 'sf-2', null);
      expect(requests.every((r) => r.method == 'PATCH' && r.url.path == '/document/parts/part-1/features/sf-2/sketch-alignment'), isTrue);
      expect(jsonDecode(requests[0].body), {
        'x_axis_ref': {'sketch_id': 's1', 'entity_type': 'line', 'entity_id': 'l1'},
      });
      expect(jsonDecode(requests[1].body), {
        'x_axis_ref': {
          'edge_ref': {'body_id': 'b', 'shape_type': 'edge', 'index': 4},
        },
      });
      expect(jsonDecode(requests[2].body), {'x_axis_ref': null});
      expect(line.sketchXAxisRef!.entityId, 'l1');
      expect(line.resolvedSketchXAxis, [0.8660254, 0.5, 0.0]);
      expect(line.resolvedSketchYAxis, [-0.5, 0.8660254, 0.0]);
      expect(line.resolvedSketchNormal, [0.0, 0.0, 1.0]);
      expect(line.resolvedSketchFrameOrigin, [1.0, 2.0, 3.0]);
      expect(line.alignedSketchXAxis, [0.8660254, 0.5, 0.0]);
    });

    test('a Sketch row from an older backend has no alignment and no frame', () {
      final dto = FeatureDto.fromJson({'type': 'sketch', 'id': 'sf', 'sketch_id': 's', 'locked': false, 'produces': 'sketch'});
      expect(dto.sketchXAxisRef, isNull);
      expect(dto.resolvedSketchXAxis, isNull);
      expect(dto.alignedSketchXAxis, isNull);
    });
  });

  group('Item 5 (2026-11-11 feedback): thin Revolve', () {
    test('createRevolveFeature sends thickness and direction only when thin; updateRevolveFeature can clear it', () async {
      final requests = <http.Request>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          requests.add(request);
          return http.Response(
              jsonEncode({
                'type': 'revolve',
                'id': 'r1',
                'sketch_feature_id': 'sf',
                'axis': {'sketch_line_ref': {'sketch_id': 's', 'entity_type': 'line', 'entity_id': 'l'}},
                'angle': 360.0,
                'mode': 'boss',
                'thickness': 2.0,
                'thickness_direction': 'symmetric',
                'locked': false,
                'produces': 'body',
              }),
              request.method == 'POST' ? 201 : 200,
              headers: {'content-type': 'application/json'});
        }),
      );
      const axis = AxisRefDto(sketchLineRef: SketchEntityRefDto(sketchId: 's', entityType: 'line', entityId: 'l'));
      final solid = await client.createRevolveFeature('p', sketchFeatureId: 'sf', axis: axis, angle: 360, mode: 'boss');
      final thin = await client.createRevolveFeature('p', sketchFeatureId: 'sf', axis: axis, angle: 360, mode: 'boss',
          thickness: 2.0, thicknessDirection: 'symmetric');
      expect(jsonDecode(requests[0].body).containsKey('thickness'), isFalse);
      expect(jsonDecode(requests[0].body).containsKey('thickness_direction'), isFalse);
      expect((jsonDecode(requests[1].body) as Map)['thickness'], 2.0);
      expect((jsonDecode(requests[1].body) as Map)['thickness_direction'], 'symmetric');
      expect(thin.thickness, 2.0);
      expect(thin.thicknessDirection, 'symmetric');
      expect(solid.id, 'r1');

      await client.updateRevolveFeature('p', 'r1', angle: 90);
      await client.updateRevolveFeature('p', 'r1', clearThickness: true);
      await client.updateRevolveFeature('p', 'r1', thickness: 3.0, thicknessDirection: 'inward');
      expect(jsonDecode(requests[2].body), {'angle': 90.0}, reason: 'omitted keeps the stored value');
      expect(jsonDecode(requests[3].body), {'thickness': null}, reason: 'an explicit null goes back to a solid revolve');
      expect(jsonDecode(requests[4].body), {'thickness': 3.0, 'thickness_direction': 'inward'});
    });
  });

  group('Item 3 (2026-11-11 feedback): Intersection curve edit', () {
    test('updateCurveFeature sends both Sketch ids and the profile-ref clears; the DTO reads the Sketches back', () async {
      final bodies = <Map<String, dynamic>>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          expect(request.method, 'PATCH');
          expect(request.url.path, '/document/parts/part-1/curve-features/c1');
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          return http.Response(
              jsonEncode({
                'type': 'curve',
                'id': 'c1',
                'curve_type': 'intersection',
                'sketch_feature_id_a': 'sa',
                'sketch_feature_id_b': 'sb',
                'locked': false,
                'produces': 'curve',
              }),
              200,
              headers: {'content-type': 'application/json'});
        }),
      );
      final dto = await client.updateCurveFeature('part-1', 'c1',
          sketchFeatureIdA: 'sa', sketchFeatureIdB: 'sb', clearProfileRefsA: true);
      expect(bodies.single, {'sketch_feature_id_a': 'sa', 'sketch_feature_id_b': 'sb', 'profile_refs_a': <dynamic>[]});
      expect(dto.curveSketchFeatureIdA, 'sa');
      expect(dto.curveSketchFeatureIdB, 'sb');
    });
  });

  group('Gear Design Workstream 8: GearPreviewDto.fromJson', () {
    test('parses a gear-kind response with reference circles', () {
      final dto = GearPreviewDto.fromJson({
        'gear_kind': 'external',
        'outline_points': [
          [1.0, 2.0],
          [3.0, 4.0],
        ],
        'pitch_radius': 20.0,
        'base_radius': 18.79,
        'addendum_radius': 22.0,
        'dedendum_radius': 17.5,
        'outer_radius': null,
        'pitch_line_y': null,
        'addendum_line_y': null,
        'dedendum_line_y': null,
        'rack_length': null,
        'warnings': ['Tooth count is low'],
      });

      expect(dto.gearKind, 'external');
      expect(dto.outlinePoints, [
        [1.0, 2.0],
        [3.0, 4.0],
      ]);
      expect(dto.pitchRadius, 20.0);
      expect(dto.addendumRadius, 22.0);
      expect(dto.pitchLineY, isNull);
      expect(dto.warnings, ['Tooth count is low']);
    });

    test('parses a rack response with reference lines instead of circles', () {
      final dto = GearPreviewDto.fromJson({
        'gear_kind': 'rack',
        'outline_points': [
          [-5.0, -2.5],
          [5.0, -2.5],
        ],
        'pitch_line_y': 0.0,
        'addendum_line_y': 2.0,
        'dedendum_line_y': -2.5,
        'rack_length': 62.8,
        'warnings': [],
      });

      expect(dto.gearKind, 'rack');
      expect(dto.pitchRadius, isNull);
      expect(dto.pitchLineY, 0.0);
      expect(dto.rackLength, 62.8);
      expect(dto.warnings, isEmpty);
    });
  });

  // X1 (F9(b)): a structured detail with a `type` and no inner `detail` string reads as the type in words, not the raw JSON.
  group('error detail text', () {
    Future<String> messageOf(Object body) async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => http.Response(jsonEncode(body), 422, headers: {'content-type': 'application/json'})),
      );
      try {
        await client.createMate('p', type: 'coincident', references: const []);
      } on ApiException catch (e) {
        return e.message;
      }
      fail('no error');
    }

    test('occurrence_not_found names the type and the path', () async {
      final message = await messageOf({
        'detail': {'type': 'occurrence_not_found', 'occurrence_id': 'asm-1/c1'}
      });
      expect(message, 'Server returned 422: occurrence not found: asm-1/c1');
    });

    test('other structured types, the gear shape and a plain string are unchanged', () async {
      expect(await messageOf({'detail': {'type': 'occurrence_is_fixed', 'message': 'occ is fixed'}}), contains('occurrence_is_fixed'),
          reason: 'other structured types keep their raw text: the AI translator matches it');
      expect(
          await messageOf({'detail': {'type': 'invalid_gear_parameters', 'detail': 'Module must be positive'}}),
          'Server returned 422: Module must be positive');
      expect(await messageOf({'detail': 'No placement satisfies these mates together.'}), 'Server returned 422: No placement satisfies these mates together.');
    });
  });

  group('Gear Design Workstream 8: DocumentApiClient previewGear', () {
    http.Response jsonResponse(Object body, {int status = 200}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    test('sends gear_kind/module/tooth_count and parses the response', () async {
      Map<String, dynamic> capturedBody = {};
      Uri? capturedUri;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'gear_kind': 'external',
            'outline_points': [
              [1.0, 0.0],
            ],
            'pitch_radius': 20.0,
            'base_radius': 18.0,
            'addendum_radius': 22.0,
            'dedendum_radius': 17.5,
            'warnings': [],
          });
        }),
      );

      final preview = await client.previewGear(gearKind: 'external', module: 2.0, toothCount: 20);

      expect(capturedUri?.path, '/document/gear/preview');
      expect(capturedBody['gear_kind'], 'external');
      expect(capturedBody['module'], 2.0);
      expect(capturedBody['tooth_count'], 20);
      expect(capturedBody.containsKey('outer_diameter'), isFalse);
      expect(capturedBody.containsKey('backing_height'), isFalse);
      expect(preview.pitchRadius, 20.0);
    });

    test('sends outer_diameter for an internal gear', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'gear_kind': 'internal',
            'outline_points': [
              [1.0, 0.0],
            ],
            'outer_radius': 50.0,
            'warnings': [],
          });
        }),
      );

      await client.previewGear(gearKind: 'internal', module: 2.0, toothCount: 40, outerDiameter: 100.0);

      expect(capturedBody['outer_diameter'], 100.0);
    });

    test('surfaces a structured 422 detail as the ApiException message', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          return http.Response(
            jsonEncode({
              'detail': {'type': 'invalid_gear_preview_parameters', 'detail': 'tooth_count must be >= 4'},
            }),
            422,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      await expectLater(
        client.previewGear(gearKind: 'external', module: 2.0, toothCount: 3),
        throwsA(
          isA<ApiException>().having((e) => e.message, 'message', contains('tooth_count must be >= 4')),
        ),
      );
    });
  });

  group('Gear Design Workstream 8: DocumentApiClient createGearFeature/createRackFeature', () {
    http.Response jsonResponse(Object body, {int status = 201}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    test('createGearFeature sends every gear field plus plane_ref', () async {
      Map<String, dynamic> capturedBody = {};
      Uri? capturedUri;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'gear',
            'id': 'gear-1',
            'locked': false,
            'produces': 'body',
            'plane_ref': {'fixed_plane': 'XY'},
            'gear_type': 'boss',
            'is_internal': false,
            'module': 2.0,
            'tooth_count': 20,
            'face_width': 5.0,
            'pressure_angle_degrees': 20.0,
            'profile_shift': 0.0,
            'backlash': 0.0,
            'root_fillet_radius': 0.0,
          });
        }),
      );

      final feature = await client.createGearFeature(
        'part-1',
        gearType: 'boss',
        isInternal: false,
        module: 2.0,
        toothCount: 20,
        faceWidth: 5.0,
        planeRef: const PlaneRefDto(fixedPlane: 'XY'),
      );

      expect(capturedUri?.path, '/document/parts/part-1/gear-features');
      expect(capturedBody['plane_ref'], {'fixed_plane': 'XY'});
      expect(capturedBody['is_internal'], false);
      expect(capturedBody['module'], 2.0);
      expect(capturedBody['tooth_count'], 20);
      // Workstream 4a: defaults reproduce a plain spur gear byte-identically.
      expect(capturedBody['helix_angle_degrees'], 0.0);
      expect(capturedBody['herringbone'], false);
      expect(feature.type, 'gear');
    });

    test('createGearFeature sends helix_angle_degrees/herringbone when set', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'gear',
            'id': 'gear-1',
            'locked': false,
            'produces': 'body',
            'plane_ref': {'fixed_plane': 'XY'},
            'gear_type': 'boss',
            'is_internal': false,
            'module': 2.0,
            'tooth_count': 20,
            'face_width': 5.0,
            'pressure_angle_degrees': 20.0,
            'profile_shift': 0.0,
            'backlash': 0.0,
            'root_fillet_radius': 0.0,
            'helix_angle_degrees': 20.0,
            'herringbone': true,
          });
        }),
      );

      await client.createGearFeature(
        'part-1',
        gearType: 'boss',
        isInternal: false,
        module: 2.0,
        toothCount: 20,
        faceWidth: 5.0,
        helixAngleDegrees: 20.0,
        herringbone: true,
      );

      expect(capturedBody['helix_angle_degrees'], 20.0);
      expect(capturedBody['herringbone'], true);
    });

    test('createRackFeature sends every rack field plus plane_ref', () async {
      Map<String, dynamic> capturedBody = {};
      Uri? capturedUri;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'rack',
            'id': 'rack-1',
            'locked': false,
            'produces': 'body',
            'plane_ref': {'fixed_plane': 'XZ'},
            'rack_type': 'boss',
            'module': 2.0,
            'tooth_count': 10,
            'face_width': 5.0,
            'pressure_angle_degrees': 20.0,
            'backlash': 0.0,
          });
        }),
      );

      final feature = await client.createRackFeature(
        'part-1',
        rackType: 'boss',
        module: 2.0,
        toothCount: 10,
        faceWidth: 5.0,
        planeRef: const PlaneRefDto(fixedPlane: 'XZ'),
      );

      expect(capturedUri?.path, '/document/parts/part-1/rack-features');
      expect(capturedBody['rack_type'], 'boss');
      expect(capturedBody['tooth_count'], 10);
      expect(capturedBody.containsKey('backing_height'), isFalse);
      expect(feature.type, 'rack');
    });
  });

  group('LOD Phase 2 chunk 4: job-mode BevelPairFeature/PlanetaryGearFeature client wiring', () {
    http.Response jsonResponse(Object body, {int status = 200}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    Map<String, dynamic> minimalMeshJson() => {
          'vertices': [
            [0.0, 0.0, 0.0],
            [1.0, 0.0, 0.0],
            [0.0, 1.0, 0.0],
          ],
          'normals': [
            [0.0, 0.0, 1.0],
            [0.0, 0.0, 1.0],
            [0.0, 0.0, 1.0],
          ],
          'triangle_indices': [
            [0, 1, 2],
          ],
        };

    test('bevelPairFeatureJson builds the same wire shape createBevelPairFeature sends', () async {
      Map<String, dynamic>? sentBody;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          sentBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'type': 'bevel_pair',
            'id': 'pair-1',
            'locked': false,
            'produces': 'body',
            'module': 4.0,
            'member_1': {'tooth_count': 20, 'profile_shift': null},
            'member_2': {'tooth_count': 40, 'profile_shift': null},
            'face_width': 15.0,
            'pressure_angle_degrees': 20.0,
            'shaft_angle_degrees': 90.0,
            'backlash': 0.0,
          }, status: 201);
        }),
      );

      await client.createBevelPairFeature(
        'part-1',
        module: 4.0,
        toothCount1: 20,
        toothCount2: 40,
        faceWidth: 15.0,
      );

      final payload = DocumentApiClient.bevelPairFeatureJson(
        module: 4.0,
        toothCount1: 20,
        toothCount2: 40,
        faceWidth: 15.0,
      );
      expect(payload, sentBody);
    });

    test('createBevelPairFeatureJob posts the given payload to the jobs route and parses a 202', () async {
      Uri? capturedUri;
      Map<String, dynamic>? capturedBody;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({'job_id': 'job-1', 'status': 'running'}, status: 202);
        }),
      );
      final payload = DocumentApiClient.bevelPairFeatureJson(
        module: 4.0,
        toothCount1: 20,
        toothCount2: 40,
        faceWidth: 15.0,
        spiralAngleDegrees: 25.0,
      );

      final job = await client.createBevelPairFeatureJob('part-1', payload);

      expect(capturedUri?.path, '/document/parts/part-1/bevel-pair-features/jobs');
      expect(capturedBody, payload);
      expect(job.jobId, 'job-1');
      expect(job.status, 'running');
    });

    test('previewBevelPairFeatureCoarse posts to the coarse-preview route and parses the Body array', () async {
      Uri? capturedUri;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          return jsonResponse([
            {'body_id': 'coarse-member-1', 'source': 'coarse', 'mesh': minimalMeshJson()},
            {'body_id': 'coarse-member-2', 'source': 'coarse', 'mesh': minimalMeshJson()},
          ]);
        }),
      );

      final bodies = await client.previewBevelPairFeatureCoarse(
        'part-1',
        DocumentApiClient.bevelPairFeatureJson(module: 4.0, toothCount1: 20, toothCount2: 40, faceWidth: 15.0),
      );

      expect(capturedUri?.path, '/document/parts/part-1/bevel-pair-features/coarse-preview');
      expect(bodies.map((b) => b.bodyId).toList(), ['coarse-member-1', 'coarse-member-2']);
      expect(bodies.every((b) => b.source == 'coarse'), isTrue);
    });

    test('planetaryGearFeatureJson/createPlanetaryGearFeatureJob/previewPlanetaryGearFeatureCoarse mirror the '
        'bevel pair ones exactly', () async {
      final requestedPaths = <String>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          requestedPaths.add('${request.method} ${request.url.path}');
          if (request.url.path.endsWith('/jobs')) {
            return jsonResponse({'job_id': 'planetary-job-1', 'status': 'running'}, status: 202);
          }
          return jsonResponse([
            {'body_id': 'coarse-sun', 'source': 'coarse', 'mesh': minimalMeshJson()},
          ]);
        }),
      );
      final payload = DocumentApiClient.planetaryGearFeatureJson(
        module: 2.0,
        sunToothCount: 20,
        ringToothCount: 60,
        planetCount: 4,
        faceWidth: 5.0,
        ringOuterDiameter: 140.0,
      );

      final job = await client.createPlanetaryGearFeatureJob('part-1', payload);
      final bodies = await client.previewPlanetaryGearFeatureCoarse('part-1', payload);

      expect(requestedPaths, contains('POST /document/parts/part-1/planetary-gear-features/jobs'));
      expect(requestedPaths, contains('POST /document/parts/part-1/planetary-gear-features/coarse-preview'));
      expect(job.jobId, 'planetary-job-1');
      expect(bodies.single.bodyId, 'coarse-sun');
    });

    test('getJobStatus parses running/succeeded (with an embedded FeatureDto result)/failed (with a structured '
        'error)', () async {
      var response = jsonResponse({'job_id': 'job-1', 'status': 'running'});
      final client = DocumentApiClient(httpClient: MockClient((request) async => response));

      final running = await client.getJobStatus('part-1', 'job-1');
      expect(running.status, 'running');
      expect(running.result, isNull);
      expect(running.error, isNull);

      response = jsonResponse({
        'job_id': 'job-1',
        'status': 'succeeded',
        'result': {
          'type': 'bevel_pair',
          'id': 'pair-1',
          'locked': false,
          'produces': 'body',
          'module': 4.0,
          'member_1': {'tooth_count': 20, 'profile_shift': null},
          'member_2': {'tooth_count': 40, 'profile_shift': null},
          'face_width': 15.0,
          'pressure_angle_degrees': 20.0,
          'shaft_angle_degrees': 90.0,
          'backlash': 0.0,
          'warnings': ['both members share the same hand of spiral'],
        },
      });
      final succeeded = await client.getJobStatus('part-1', 'job-1');
      expect(succeeded.status, 'succeeded');
      expect(succeeded.result?.id, 'pair-1');
      expect(succeeded.result?.warnings, ['both members share the same hand of spiral']);

      response = jsonResponse({
        'job_id': 'job-1',
        'status': 'failed',
        'error': {'type': 'bevel_failed', 'detail': 'unresolvable spiral bevel pair'},
      });
      final failed = await client.getJobStatus('part-1', 'job-1');
      expect(failed.status, 'failed');
      expect(failed.result, isNull);
      expect(failed.error?['detail'], 'unresolvable spiral bevel pair');
    });

    test('cancelJob posts to the cancel route and parses the response', () async {
      Uri? capturedUri;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          return jsonResponse({'job_id': 'job-1', 'status': 'running'});
        }),
      );

      final result = await client.cancelJob('part-1', 'job-1');

      expect(capturedUri?.path, '/document/parts/part-1/jobs/job-1/cancel');
      expect(result.status, 'running');
    });

    test('a 404 propagates as an ApiException with statusCode 404 (needed to tell a dead job apart from a '
        'transient network error when resuming a poll)', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => jsonResponse({'detail': 'job not found'}, status: 404)),
      );

      await expectLater(
        () => client.getJobStatus('part-1', 'unknown-job'),
        throwsA(isA<ApiException>().having((e) => e.statusCode, 'statusCode', 404)),
      );
    });
  });

  group('Phase 6 (docs/assembly-scope.md §3): DocumentApiClient Mate CRUD + solve', () {
    http.Response jsonResponse(Object body, {int status = 200}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    Map<String, dynamic> mateJson({double? value, bool flipped = false}) => {
          'id': 'mate-1',
          'type': 'coincident',
          'references': [
            {
              'occurrence_id': 'occ-1',
              'subshape_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 2},
              'plane_ref': null,
              'point_ref': null,
            },
            {
              'occurrence_id': '',
              'subshape_ref': {'body_id': 'body-2', 'shape_type': 'face', 'index': 5},
              'plane_ref': null,
              'point_ref': null,
            },
          ],
          'value': value,
          'flipped': flipped,
          'suppressed': false,
        };

    test('MateEntityRefDto.toJson round-trips a subshape_ref-only reference', () {
      const ref = MateEntityRefDto(
        occurrenceId: 'occ-1',
        subshapeRef: SubShapeRefDto(bodyId: 'body-1', shapeType: 'face', index: 2),
      );
      expect(ref.toJson(), {
        'occurrence_id': 'occ-1',
        'subshape_ref': {'body_id': 'body-1', 'shape_type': 'face', 'index': 2},
      });
    });

    test('createMate posts type/references/flipped and omits value when not given', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse(mateJson(), status: 201);
        }),
      );

      final mate = await client.createMate(
        'part-1',
        type: 'coincident',
        references: const [
          MateEntityRefDto(
            occurrenceId: 'occ-1',
            subshapeRef: SubShapeRefDto(bodyId: 'body-1', shapeType: 'face', index: 2),
          ),
          MateEntityRefDto(
            occurrenceId: '',
            subshapeRef: SubShapeRefDto(bodyId: 'body-2', shapeType: 'face', index: 5),
          ),
        ],
      );

      expect(capturedBody['type'], 'coincident');
      expect(capturedBody['flipped'], false);
      expect(capturedBody.containsKey('value'), isFalse);
      expect((capturedBody['references'] as List).length, 2);
      expect(mate.id, 'mate-1');
      expect(mate.references.first.occurrenceId, 'occ-1');
    });

    test('createMate sends value/flipped when given', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse(mateJson(value: 25.0, flipped: true), status: 201);
        }),
      );

      final mate = await client.createMate(
        'part-1',
        type: 'distance',
        references: const [
          MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'vertex', index: 0)),
          MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'vertex', index: 0)),
        ],
        value: 25.0,
        flipped: true,
      );

      expect(capturedBody['value'], 25.0);
      expect(capturedBody['flipped'], true);
      expect(mate.value, 25.0);
      expect(mate.flipped, true);
    });

    test('createMate sends the branch only when given, and MateDto reads it back', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({...mateJson(value: 12.0), 'alignment': 'anti_aligned', 'secondary_flip': true}, status: 201);
        }),
      );
      const refs = [
        MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
        MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
      ];
      var mate = await client.createMate('part-1', type: 'distance', references: refs, value: 12.0);
      expect(capturedBody.containsKey('alignment'), isFalse);
      expect(capturedBody.containsKey('secondary_flip'), isFalse);
      expect(mate.alignment, 'anti_aligned');
      expect(mate.secondaryFlip, isTrue);
      mate = await client.createMate('part-1', type: 'distance', references: refs, value: 12.0, alignment: 'aligned', secondaryFlip: false);
      expect(capturedBody['alignment'], 'aligned');
      expect(capturedBody['secondary_flip'], false);
    });

    test('a mate response without the branch (an older backend) reads as Closest', () {
      final mate = MateDto.fromJson(mateJson());
      expect(mate.alignment, isNull);
      expect(mate.secondaryFlip, isNull);
    });

    test('updateMate only sends the fields supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse(mateJson(value: 30.0));
        }),
      );

      await client.updateMate('part-1', 'mate-1', value: 30.0);

      expect(capturedBody, {'value': 30.0});
    });

    test('deleteMate calls DELETE and completes with no error on a 204', () async {
      Uri? capturedUri;
      String? capturedMethod;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedMethod = request.method;
          return http.Response('', 204);
        }),
      );

      await client.deleteMate('part-1', 'mate-1');

      expect(capturedMethod, 'DELETE');
      expect(capturedUri?.path, '/document/parts/part-1/mates/mate-1');
    });

    // Assembly-audit gap [27] (`docs/assembly-scope.md`): the first delete
    // an Occurrence has ever had, plus its own client-supplied-id restore
    // (Undo).
    test('deleteOccurrence calls DELETE and completes with no error on a 204', () async {
      Uri? capturedUri;
      String? capturedMethod;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedMethod = request.method;
          return http.Response('', 204);
        }),
      );

      await client.deleteOccurrence('part-1', 'occ-1');

      expect(capturedMethod, 'DELETE');
      expect(capturedUri?.path, '/document/parts/part-1/occurrences/occ-1');
    });

    test('createOccurrence POSTs the full restore body, preserving the id', () async {
      Uri? capturedUri;
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'id': 'occ-1',
            'external_ref': 'parts/bracket.didsa',
            'resolved_part_id': null,
            'name_override': null,
            'transform': {
              'translation': [1.0, 2.0, 3.0],
              'rotation_axis': [0.0, 0.0, 1.0],
              'rotation_angle_degrees': 0.0,
            },
            'suppressed': false,
            'hidden': true,
            'fixed': false,
            'color': '#AABBCC',
          }, status: 201);
        }),
      );

      final restored = await client.createOccurrence(
        'part-1',
        OccurrenceDto(
          id: 'occ-1',
          externalRef: 'parts/bracket.didsa',
          transform: RigidTransformDto(
            translation: [1.0, 2.0, 3.0],
            rotationAxis: [0.0, 0.0, 1.0],
            rotationAngleDegrees: 0.0,
          ),
          hidden: true,
          color: '#AABBCC',
        ),
      );

      expect(capturedUri?.path, '/document/parts/part-1/occurrences');
      expect(capturedBody['id'], 'occ-1');
      expect(capturedBody['hidden'], isTrue);
      expect(capturedBody['color'], '#AABBCC');
      expect(restored.id, 'occ-1');
      expect(restored.hidden, isTrue);
      expect(restored.color, '#AABBCC');
    });

    test('solveForOccurrence posts to the solve endpoint and parses the returned Occurrence', () async {
      Uri? capturedUri;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          return jsonResponse({
            'id': 'occ-1',
            'external_ref': 'parts/bracket.didsa',
            'resolved_part_id': 'part-2',
            'name_override': null,
            'transform': {
              'translation': [1.0, 2.0, 3.0],
              'rotation_axis': [0.0, 0.0, 1.0],
              'rotation_angle_degrees': 45.0,
            },
            'suppressed': false,
            'hidden': false,
          });
        }),
      );

      final occurrence = await client.solveForOccurrence('part-1', 'occ-1');

      expect(capturedUri?.path, '/document/parts/part-1/occurrences/occ-1/solve');
      expect(occurrence.transform.translation, [1.0, 2.0, 3.0]);
    });

    test('solveForOccurrence surfaces a mate_solve_did_not_converge 422 as an ApiException', () async {
      final client = DocumentApiClient(
        httpClient: MockClient(
          (request) async => jsonResponse({
            'detail': {'type': 'mate_solve_did_not_converge', 'occurrence_id': 'occ-1', 'dof': 2},
          }, status: 422),
        ),
      );

      await expectLater(
        () => client.solveForOccurrence('part-1', 'occ-1'),
        throwsA(isA<ApiException>().having((e) => e.statusCode, 'statusCode', 422)),
      );
    });

    // Test report item 3 (New Mate ghost preview).
    test('previewMateSolve posts the Mate payload and parses a converged result', () async {
      Uri? capturedUri;
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'converged': true,
            'transform': {
              'translation': [1.0, 2.0, 3.0],
              'rotation_axis': [0.0, 0.0, 1.0],
              'rotation_angle_degrees': 90.0,
            },
          });
        }),
      );

      final result = await client.previewMateSolve(
        'part-1',
        'occ-1',
        type: 'concentric',
        references: const [
          MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
          MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
        ],
        allowRotation: false,
      );

      expect(capturedUri?.path, '/document/parts/part-1/occurrences/occ-1/preview-mate-solve');
      expect(capturedBody['type'], 'concentric');
      expect(capturedBody['allow_rotation'], false);
      expect(result.converged, isTrue);
      expect(result.transform?.translation, [1.0, 2.0, 3.0]);
    });

    test('previewMateSolve parses every moved member and sends replace_mate_id / movement', () async {
      Uri? capturedUri;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          Map<String, dynamic> pose(double x) => {
                'translation': [x, 0.0, 0.0],
                'rotation_axis': [0.0, 0.0, 1.0],
                'rotation_angle_degrees': 0.0,
              };
          return jsonResponse({
            'converged': true,
            'transform': pose(1.0),
            'movement_used': 'group',
            'members': [
              {'occurrence_id': 'occ-1', 'transform': pose(1.0)},
              {'occurrence_id': 'occ-2', 'transform': pose(5.0)},
            ],
          });
        }),
      );

      final result = await client.previewMateSolve(
        'part-1',
        'occ-1',
        type: 'distance',
        value: 10,
        references: const [
          MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
          MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
        ],
        movement: 'auto',
        replaceMateId: 'mate-9',
      );

      expect(capturedUri?.queryParameters, {'movement': 'auto', 'replace_mate_id': 'mate-9'});
      expect(result.members.map((m) => m.occurrenceId), ['occ-1', 'occ-2']);
      expect(result.members[1].transform.translation, [5.0, 0.0, 0.0]);
    });

    test('previewMateSolve without members (an older backend) parses an empty list', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => jsonResponse({'converged': false, 'transform': null})),
      );
      final result = await client.previewMateSolve(
        'part-1',
        'occ-1',
        type: 'distance',
        references: const [
          MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
          MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
        ],
      );
      expect(result.members, isEmpty);
    });

    test('createMate / updateMate send solve and occurrence_id as query parameters only when given', () async {
      final seen = <Uri>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          seen.add(request.url);
          return jsonResponse(mateJson(), status: request.method == 'POST' ? 201 : 200);
        }),
      );
      const refs = [
        MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
        MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
      ];

      await client.createMate('part-1', type: 'coincident', references: refs);
      await client.createMate('part-1', type: 'coincident', references: refs, solve: 'auto', solveOccurrenceId: 'occ-1');
      await client.updateMate('part-1', 'mate-1', value: 3, solve: 'group');

      expect(seen[0].hasQuery, isFalse);
      expect(seen[1].queryParameters, {'solve': 'auto', 'occurrence_id': 'occ-1'});
      expect(seen[2].path, '/document/parts/part-1/mates/mate-1');
      expect(seen[2].queryParameters, {'solve': 'group'});
    });

    test('previewMateSolve parses branch_changes / blocked_by / conflicting (Phase 2b)', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => jsonResponse({
              'converged': true,
              'transform': null,
              'branch_changes': [
                {'mate_id': 'mate-1', 'field': 'secondary_flip', 'from': false, 'to': true},
                {'mate_id': 'mate-2', 'field': 'alignment', 'from': 'aligned', 'to': 'anti_aligned'},
              ],
              'blocked_by': ['mate-3'],
              'conflicting': ['mate-4'],
            })),
      );
      const refs = [
        MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
        MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
      ];
      final result = await client.previewMateSolve('part-1', 'occ-1', type: 'distance', references: refs);
      expect(result.branchChanges.map((c) => c.mateId), ['mate-1', 'mate-2']);
      expect(result.branchChanges[0].from, false);
      expect(result.branchChanges[0].to, true);
      expect(result.branchChanges[1].to, 'anti_aligned');
      expect(result.blockedBy, ['mate-3']);
      expect(result.conflicting, ['mate-4']);
      // The confirmed form drops `from`.
      expect(result.branchChanges[1].toJson(), {'mate_id': 'mate-2', 'field': 'alignment', 'to': 'anti_aligned'});
    });

    test('previewMateSolve parses budget_exhausted (M1.1) and reads an absent field (an older backend) as false', () async {
      const refs = [
        MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
        MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
      ];
      for (final (body, want) in <(Map<String, dynamic>, bool)>[
        ({'converged': true, 'transform': null, 'budget_exhausted': true}, true),
        ({'converged': true, 'transform': null, 'budget_exhausted': false}, false),
        ({'converged': true, 'transform': null}, false),
      ]) {
        final client = DocumentApiClient(httpClient: MockClient((request) async => jsonResponse(body)));
        final result = await client.previewMateSolve('part-1', 'occ-1', type: 'distance', references: refs);
        expect(result.budgetExhausted, want, reason: '$body');
      }
      expect(const MateSolvePreviewDto(converged: true).budgetExhausted, isFalse);
    });

    test('previewMateSolve parses controls, resolved and alternatives, and sends the named branch (Phase 3)', () async {
      Map<String, dynamic> capturedBody = {};
      Map<String, dynamic> pose(double x) => {
            'translation': [x, 0.0, 0.0],
            'rotation_axis': [0.0, 0.0, 1.0],
            'rotation_angle_degrees': 0.0,
          };
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse({
            'converged': true,
            'transform': pose(1.0),
            'controls': ['alignment', 'secondary_flip'],
            'resolved': {'alignment': 'anti_aligned', 'secondary_flip': true},
            'alternatives': [
              {
                'alignment': 'anti_aligned',
                'secondary_flip': true,
                'members': [
                  {'occurrence_id': 'occ-1', 'transform': pose(1.0)},
                ],
                'movement_cost': 3.5,
              },
              {'alignment': 'aligned', 'secondary_flip': null, 'members': [], 'movement_cost': 9},
            ],
          });
        }),
      );
      const refs = [
        MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
        MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
      ];
      final result = await client.previewMateSolve(
        'part-1', 'occ-1',
        type: 'distance', value: 10, references: refs, alignment: 'aligned', secondaryFlip: false,
      );
      expect(capturedBody['alignment'], 'aligned');
      expect(capturedBody['secondary_flip'], false);
      expect(result.controls, ['alignment', 'secondary_flip']);
      expect(result.resolved?.alignment, 'anti_aligned');
      expect(result.resolved?.secondaryFlip, isTrue);
      expect(result.alternatives, hasLength(2));
      expect(result.alternatives[0].members.single.occurrenceId, 'occ-1');
      expect(result.alternatives[0].movementCost, 3.5);
      expect(result.alternatives[1].secondaryFlip, isNull);

      // Closest: the fields are left out, not sent as null.
      await client.previewMateSolve('part-1', 'occ-1', type: 'distance', value: 10, references: refs);
      expect(capturedBody.containsKey('alignment'), isFalse);
      expect(capturedBody.containsKey('secondary_flip'), isFalse);
    });

    test('updateMate sends the branch only when given (Phase 3)', () async {
      final bodies = <Map<String, dynamic>>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          return jsonResponse(mateJson());
        }),
      );
      await client.updateMate('part-1', 'mate-1', value: 3);
      await client.updateMate('part-1', 'mate-1', alignment: 'aligned', secondaryFlip: true);
      expect(bodies[0].containsKey('alignment'), isFalse);
      expect(bodies[0].containsKey('secondary_flip'), isFalse);
      expect(bodies[1]['alignment'], 'aligned');
      expect(bodies[1]['secondary_flip'], true);
    });

    test('a preview from a backend without the Phase 3 fields has no controls', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => jsonResponse({'converged': false, 'transform': null})),
      );
      final result = await client.previewMateSolve('p', 'o', type: 'coincident', references: const [
        MateEntityRefDto(occurrenceId: 'o', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
        MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
      ]);
      expect(result.controls, isEmpty);
      expect(result.resolved, isNull);
      expect(result.alternatives, isEmpty);
    });

    test('createMate / updateMate send branch_changes only when given (Phase 2b)', () async {
      final bodies = <Map<String, dynamic>>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          return jsonResponse(mateJson(), status: request.method == 'POST' ? 201 : 200);
        }),
      );
      const refs = [
        MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
        MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
      ];
      const change = BranchChangeDto(mateId: 'mate-1', field: 'secondary_flip', from: false, to: true);
      await client.createMate('part-1', type: 'coincident', references: refs);
      await client.createMate('part-1', type: 'coincident', references: refs, branchChanges: const [change]);
      await client.updateMate('part-1', 'mate-1', value: 3);
      await client.updateMate('part-1', 'mate-1', value: 3, branchChanges: const [change]);
      expect(bodies[0].containsKey('branch_changes'), isFalse);
      expect(bodies[1]['branch_changes'], [
        {'mate_id': 'mate-1', 'field': 'secondary_flip', 'to': true},
      ]);
      expect(bodies[2].containsKey('branch_changes'), isFalse);
      expect(bodies[3]['branch_changes'], [
        {'mate_id': 'mate-1', 'field': 'secondary_flip', 'to': true},
      ]);
    });

    test('previewMateSolve parses an unconverged result with a null transform', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => jsonResponse({'converged': false, 'transform': null})),
      );

      final result = await client.previewMateSolve(
        'part-1',
        'occ-1',
        type: 'distance',
        references: const [
          MateEntityRefDto(occurrenceId: 'occ-1', subshapeRef: SubShapeRefDto(bodyId: 'b1', shapeType: 'face', index: 0)),
          MateEntityRefDto(occurrenceId: '', subshapeRef: SubShapeRefDto(bodyId: 'b2', shapeType: 'face', index: 1)),
        ],
      );

      expect(result.converged, isFalse);
      expect(result.transform, isNull);
    });
  });

  group('Phase 7 (docs/assembly-scope.md §3 item 7): DocumentApiClient ComponentPattern CRUD', () {
    http.Response jsonResponse(Object body, {int status = 200}) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

    Map<String, dynamic> patternJson({
      String patternType = 'linear',
      int count = 3,
      double spacing = 10.0,
      Map<String, dynamic>? axis,
      int countAngular = 1,
      double angleTotal = 360.0,
      bool suppressed = false,
    }) =>
        {
          'id': 'pat-1',
          'source_occurrence_ids': ['occ-1'],
          'pattern_type': patternType,
          'direction': [1.0, 0.0, 0.0],
          'count': count,
          'spacing': spacing,
          'reverse': false,
          'axis': axis,
          'count_angular': countAngular,
          'angle_total': angleTotal,
          'reverse_angular': false,
          'suppressed': suppressed,
        };

    test('ComponentPatternAxisDto.toJson/fromJson round-trips', () {
      const axis = ComponentPatternAxisDto(origin: [1.0, 2.0, 3.0], direction: [0.0, 1.0, 0.0]);
      final json = axis.toJson();
      expect(json, {
        'origin': [1.0, 2.0, 3.0],
        'direction': [0.0, 1.0, 0.0],
      });
      final parsed = ComponentPatternAxisDto.fromJson(json);
      expect(parsed.origin, [1.0, 2.0, 3.0]);
      expect(parsed.direction, [0.0, 1.0, 0.0]);
    });

    test('listComponentPatterns parses the returned list', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => jsonResponse([patternJson()])),
      );

      final patterns = await client.listComponentPatterns('part-1');

      expect(patterns, hasLength(1));
      expect(patterns.first.id, 'pat-1');
      expect(patterns.first.patternType, 'linear');
      expect(patterns.first.count, 3);
    });

    test('createComponentPattern posts every linear field', () async {
      Map<String, dynamic> capturedBody = {};
      Uri? capturedUri;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse(patternJson(), status: 201);
        }),
      );

      final pattern = await client.createComponentPattern(
        'part-1',
        sourceOccurrenceIds: ['occ-1'],
        patternType: 'linear',
        direction: const [1.0, 0.0, 0.0],
        count: 3,
        spacing: 10.0,
      );

      expect(capturedUri?.path, '/document/parts/part-1/component-patterns');
      expect(capturedBody['source_occurrence_ids'], ['occ-1']);
      expect(capturedBody['pattern_type'], 'linear');
      expect(capturedBody['count'], 3);
      expect(capturedBody['spacing'], 10.0);
      expect(capturedBody.containsKey('axis'), isFalse);
      expect(pattern.id, 'pat-1');
    });

    test('createComponentPattern includes axis when given, for a circular pattern', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse(
            patternJson(
              patternType: 'circular',
              axis: {
                'origin': [0.0, 0.0, 0.0],
                'direction': [0.0, 0.0, 1.0],
              },
              countAngular: 4,
            ),
            status: 201,
          );
        }),
      );

      final pattern = await client.createComponentPattern(
        'part-1',
        sourceOccurrenceIds: ['occ-1'],
        patternType: 'circular',
        axis: const ComponentPatternAxisDto(origin: [0.0, 0.0, 0.0], direction: [0.0, 0.0, 1.0]),
        countAngular: 4,
      );

      expect(capturedBody['axis'], {
        'origin': [0.0, 0.0, 0.0],
        'direction': [0.0, 0.0, 1.0],
      });
      expect(pattern.patternType, 'circular');
      expect(pattern.countAngular, 4);
    });

    test('updateComponentPattern only sends the fields supplied', () async {
      Map<String, dynamic> capturedBody = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
          return jsonResponse(patternJson(count: 5));
        }),
      );

      await client.updateComponentPattern('part-1', 'pat-1', count: 5);

      expect(capturedBody, {'count': 5});
    });

    test('dissolveComponentPattern POSTs to .../dissolve and parses the new occurrences and the rename map', () async {
      Uri? capturedUri;
      String? capturedMethod;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedMethod = request.method;
          return http.Response(
            jsonEncode({
              'occurrences': [
                {
                  'id': 'new-1',
                  'external_ref': 'parts/a.didsa',
                  'resolved_part_id': 'a-part',
                  'name_override': 'Rail (2)',
                  'transform': {'translation': [300.0, 0.0, 0.0], 'rotation_axis': [0.0, 0.0, 1.0], 'rotation_angle_degrees': 0.0},
                  'suppressed': false,
                  'hidden': false,
                  'fixed': false,
                },
              ],
              'renamed': {'src#pattern:pat-1:1': 'new-1'},
            }),
            200,
          );
        }),
      );

      final result = await client.dissolveComponentPattern('part-1', 'pat-1');

      expect(capturedMethod, 'POST');
      expect(capturedUri?.path, '/document/parts/part-1/component-patterns/pat-1/dissolve');
      expect(result.occurrences.single.id, 'new-1');
      expect(result.occurrences.single.nameOverride, 'Rail (2)');
      expect(result.renamed, {'src#pattern:pat-1:1': 'new-1'});
    });

    test('deleteComponentPattern calls DELETE and completes with no error on a 204', () async {
      Uri? capturedUri;
      String? capturedMethod;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          capturedMethod = request.method;
          return http.Response('', 204);
        }),
      );

      await client.deleteComponentPattern('part-1', 'pat-1');

      expect(capturedMethod, 'DELETE');
      expect(capturedUri?.path, '/document/parts/part-1/component-patterns/pat-1');
    });
  });

  // Assembly-audit gap [29] (`docs/assembly-scope.md`): exportAssemblyPart's
  // own path segment ('/export/assembly-<format>') is genuinely distinct
  // from exportPart's ('/export/<format>').
  group('DocumentApiClient.exportAssemblyPart', () {
    test('GETs the assembly-scoped path for the given format and returns the raw bytes', () async {
      Uri? capturedUri;
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          capturedUri = request.url;
          return http.Response.bytes(bytes, 200);
        }),
      );

      final result = await client.exportAssemblyPart('part-1', 'step');

      expect(capturedUri?.path, '/document/parts/part-1/export/assembly-step');
      expect(result, bytes);
    });

    test('a non-2xx response surfaces as an ApiException', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => http.Response('no geometry to export', 400)),
      );

      await expectLater(
        () => client.exportAssemblyPart('part-1', 'stl'),
        throwsA(isA<ApiException>()),
      );
    });
  });

  group('DocumentApiClient.getConstraintStatus (item 7)', () {
    test('GETs /constraint-status and maps each status; an unknown one reads as under-constrained', () async {
      Uri? requested;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          requested = request.url;
          return http.Response(
            jsonEncode({
              'a': {'status': 'fixed', 'dof': 0},
              'b': {'status': 'fully_constrained', 'dof': 0},
              'c': {'status': 'under_constrained', 'dof': 3},
              'd': {'status': 'over_constrained', 'dof': 1},
              'e': {'status': 'something_new', 'dof': 6},
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      final status = await client.getConstraintStatus('part-1');

      expect(requested?.path, '/document/parts/part-1/constraint-status');
      expect(status['a']?.state, ConstraintState.fixed);
      expect(status['b']?.state, ConstraintState.fullyConstrained);
      expect(status['c']?.state, ConstraintState.underConstrained);
      expect(status['c']?.dof, 3);
      expect(status['d']?.state, ConstraintState.overConstrained);
      expect(status['e']?.state, ConstraintState.underConstrained);
    });
  });

  group('Hide / Show as Part state', () {
    test('PartDto reads hidden_feature_ids and hidden_origin_items, defaulting to nothing hidden', () {
      final withState = PartDto.fromJson({
        'id': 'p',
        'name': 'P',
        'feature_ids': <String>[],
        'hidden_feature_ids': ['f1', 'f2'],
        'hidden_origin_items': ['XY', 'XZ', 'YZ'],
      });
      expect(withState.hiddenFeatureIds, ['f1', 'f2']);
      expect(withState.referencePlanesHidden, isTrue);

      final none = PartDto.fromJson({'id': 'p', 'name': 'P', 'feature_ids': <String>[]});
      expect(none.hiddenFeatureIds, isEmpty);
      expect(none.referencePlanesHidden, isFalse);
      expect(none.hiddenOriginItems, isEmpty);
    });

    test('PartDto reads the Origin items; planes derive from them; the removed plane fields are not read', () {
      final one = PartDto.fromJson({
        'id': 'p',
        'name': 'P',
        'feature_ids': <String>[],
        'hidden_origin_items': ['XZ'],
      });
      expect(one.hiddenReferencePlanes, {'XZ'});
      expect(one.referencePlanesHidden, isFalse);

      final list = PartDto.fromJson({
        'id': 'p',
        'name': 'P',
        'feature_ids': <String>[],
        'hidden_origin_items': ['YZ', 'XY', 'XZ', 'bogus', 'x'],
      });
      expect(list.hiddenReferencePlanes, {'XY', 'XZ', 'YZ'});
      expect(list.referencePlanesHidden, isTrue);

      final removedFields = PartDto.fromJson({
        'id': 'p',
        'name': 'P',
        'feature_ids': <String>[],
        'reference_planes_hidden': true,
        'hidden_reference_planes': ['XY'],
      });
      expect(removedFields.hiddenOriginItems, isEmpty);
      expect(PartVisibilityDto.fromJson({'reference_planes_hidden': true}).hiddenOriginItems, isEmpty);
      expect(PartVisibilityDto.fromJson({'hidden_feature_ids': []}).hiddenReferencePlanes, isEmpty);
    });

    test('setVisibility PATCHes the visibility route with the targets given and returns the Part\'s whole state', () async {
      http.Request? captured;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          captured = request;
          return http.Response(
            jsonEncode({
              'hidden_feature_ids': ['f1'],
              'hidden_origin_items': ['XY', 'XZ', 'YZ'],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      final state = await client.setVisibility(
        'part-1',
        hidden: true,
        featureIds: ['f1'],
        categories: ['sketch'],
        originItemIds: ['XY', 'XZ', 'YZ'],
      );

      expect(captured!.method, 'PATCH');
      expect(captured!.url.path, '/document/parts/part-1/visibility');
      expect(jsonDecode(captured!.body), {
        'hidden': true,
        'feature_ids': ['f1'],
        'categories': ['sketch'],
        'origin_item_ids': ['XY', 'XZ', 'YZ'],
      });
      expect(state.hiddenFeatureIds, {'f1'});
      expect(state.referencePlanesHidden, isTrue);
    });

    test('a 422 from the backend is an ApiException', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async => http.Response(jsonEncode({'detail': 'Unknown feature ids: x'}), 422)),
      );
      expect(
        () => client.setVisibility('part-1', hidden: true, featureIds: ['x']),
        throwsA(isA<ApiException>().having((e) => e.message, 'message', contains('Unknown feature ids'))),
      );
    });
  });

  group('an answer that cannot be read (P3 review)', () {
    DocumentApiClient client(String body) =>
        DocumentApiClient(httpClient: MockClient((request) async => http.Response(body, 200)));

    test('a 200 that is not JSON (a proxy page) is an ApiException with a short message, not the page', () async {
      final error = await client('<html>proxy error</html>').getPartMesh('part-1').then<Object?>((_) => null, onError: (Object e) => e);
      expect(error, isA<ApiException>());
      expect((error as ApiException).message, DocumentApiClient.unreadableAnswerMessage);
      expect(error.message, isNot(contains('proxy')));
      expect(error.statusCode, 200, reason: 'the server took the request: not retried as a transport failure');
    });

    test('JSON of the wrong shape (an empty body for a list) is the same ApiException', () async {
      await expectLater(
        client('').listFeatures('part-1'),
        throwsA(isA<ApiException>().having((e) => e.message, 'message', DocumentApiClient.unreadableAnswerMessage)),
      );
      await expectLater(
        client('{"not": "a list"}').getPartMesh('part-1'),
        throwsA(isA<ApiException>().having((e) => e.message, 'message', DocumentApiClient.unreadableAnswerMessage)),
      );
    });
  });

  group('Origin O3a (docs/origin-scope.md sections 4.2 and 7)', () {
    test('a Revolve sends and reads its axis as `axis` (an Origin axis is `fixed_axis`)', () async {
      final bodies = <Map<String, dynamic>>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          return http.Response(
              jsonEncode({
                'type': 'revolve',
                'id': 'r1',
                'sketch_feature_id': 'sf',
                'axis': {'fixed_axis': 'z'},
                'angle': 360.0,
                'mode': 'boss',
                'locked': false,
                'produces': 'body',
              }),
              request.method == 'POST' ? 201 : 200,
              headers: {'content-type': 'application/json'});
        }),
      );
      final created = await client.createRevolveFeature('p', sketchFeatureId: 'sf', axis: const AxisRefDto.fixed('z'), angle: 360, mode: 'boss');
      expect(bodies.single['axis'], {'fixed_axis': 'z'});
      expect(bodies.single.containsKey('axis_ref'), isFalse);
      expect(created.axis?.fixedAxis, 'z');
      expect(created.axisRef, isNull);
      await client.updateRevolveSurfaceFeature('p', 'r1', axis: AxisRefDto(edgeRef: const SubShapeRefDto(bodyId: 'b', shapeType: 'edge', index: 3)));
      expect(bodies.last['axis'], {'edge_ref': {'body_id': 'b', 'shape_type': 'edge', 'index': 3}});
    });

    test('a Revolve answer reads its Sketch Line from `axis.sketch_line_ref`', () {
      final dto = FeatureDto.fromJson({
        'type': 'revolve',
        'id': 'r1',
        'sketch_feature_id': 'sf',
        'axis': {'sketch_line_ref': {'sketch_id': 's', 'entity_type': 'line', 'entity_id': 'l'}},
        'angle': 90.0,
        'locked': false,
        'produces': 'body',
      });
      expect(dto.axisRef?.entityId, 'l');
      expect(dto.axis?.sketchLineRef?.sketchId, 's');
    });

    test('PointRefDto carries fixed_point; MeasureEntityRefDto sends origin_item or subshape_ref; the angle is read', () {
      expect(const PointRefDto(fixedPoint: 'origin').toJson(), {'fixed_point': 'origin'});
      expect(PointRefDto.fromJson({'fixed_point': 'origin'}).fixedPoint, 'origin');
      expect(const MeasureEntityRefDto(occurrenceId: '', originItem: 'XY').toJson(), {'occurrence_id': '', 'origin_item': 'XY'});
      expect(
        const MeasureEntityRefDto(occurrenceId: 'o1', subshapeRef: SubShapeRefDto(bodyId: 'b', shapeType: 'face', index: 1)).toJson(),
        {'occurrence_id': 'o1', 'subshape_ref': {'body_id': 'b', 'shape_type': 'face', 'index': 1}},
      );
      expect(MeasurementResultDto.fromJson({'distance': 5.0, 'angle_degrees': 90.0}).angleDegrees, 90.0);
      expect(MeasurementResultDto.fromJson({'distance': 5.0}).angleDegrees, isNull);
    });

    test('Part and visibility answers read hidden_origin_items only; setVisibility sends origin_item_ids', () async {
      final part = PartDto.fromJson({
        'id': 'p',
        'name': 'P',
        'feature_ids': [],
        'hidden_origin_items': ['origin', 'y', 'XZ', 'bogus'],
      });
      expect(part.hiddenOriginItems, {'origin', 'y', 'XZ'});
      expect(part.hiddenReferencePlanes, {'XZ'});
      final bodies = <Map<String, dynamic>>[];
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          return http.Response(jsonEncode({'hidden_feature_ids': [], 'hidden_origin_items': ['x']}), 200,
              headers: {'content-type': 'application/json'});
        }),
      );
      final state = await client.setVisibility('p', hidden: true, originItemIds: ['x']);
      expect(bodies.single['origin_item_ids'], ['x']);
      expect(state.hiddenOriginItems, {'x'});
      await client.setVisibility('p', hidden: true, featureIds: ['f']);
      expect(bodies.last.containsKey('origin_item_ids'), isFalse);
    });
  });
  group('DocumentApiClient.mateToOrigin (Origin O4)', () {
    test('POSTs to the occurrence\'s mate-to-origin route and reads the three mates', () async {
      late http.Request seen;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          seen = request;
          return http.Response(
            jsonEncode([
              for (final plane in ['XY', 'XZ', 'YZ'])
                {
                  'id': 'm-$plane',
                  'type': 'coincident',
                  'references': [
                    {'occurrence_id': 'occ-1', 'plane_ref': {'fixed_plane': plane}},
                    {'occurrence_id': '', 'plane_ref': {'fixed_plane': plane}},
                  ],
                  'flipped': false,
                  'suppressed': false,
                },
            ]),
            201,
          );
        }),
      );
      final mates = await client.mateToOrigin('part-1', 'occ-1');
      expect(seen.method, 'POST');
      expect(seen.url.path, '/document/parts/part-1/occurrences/occ-1/mate-to-origin');
      expect(mates.map((m) => m.references.first.planeRef!.fixedPlane), ['XY', 'XZ', 'YZ']);
      expect(mates.every((m) => m.references.last.occurrenceId == ''), isTrue);
    });

    test('a structured refusal carries its detail type', () async {
      final client = DocumentApiClient(
        httpClient: MockClient((_) async => http.Response(jsonEncode({'detail': {'type': 'occurrence_is_fixed', 'occurrence_id': 'occ-1'}}), 422)),
      );
      await expectLater(
        client.mateToOrigin('part-1', 'occ-1'),
        throwsA(isA<ApiException>().having((e) => e.detailType, 'detailType', 'occurrence_is_fixed').having((e) => e.statusCode, 'statusCode', 422)),
      );
      final plain = DocumentApiClient(httpClient: MockClient((_) async => http.Response(jsonEncode({'detail': 'nope'}), 404)));
      await expectLater(plain.mateToOrigin('part-1', 'x'), throwsA(isA<ApiException>().having((e) => e.detailType, 'detailType', isNull)));
    });
  });
  group('O7: DocumentApiClient updateMoveBodyFeature clears the turn with an explicit null', () {
    Future<Map<String, dynamic>> sentBody(Future<void> Function(DocumentApiClient client) call) async {
      Map<String, dynamic> captured = {};
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          expect(request.method, 'PATCH');
          expect(request.url.path, '/document/parts/part-1/move-body-features/mb-1');
          captured = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'type': 'move_body',
              'id': 'mb-1',
              'locked': false,
              'produces': 'body',
              'body_id': 'b1',
              'delta': [0.0, 0.0, 0.0],
              'rotation_axis': null,
              'rotation_angle_degrees': 0.0,
              'make_copy': false,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      await call(client);
      return captured;
    }

    test('an omitted axis stays out of the body (the backend keeps it)', () async {
      final body = await sentBody((c) async {
        await c.updateMoveBodyFeature('part-1', 'mb-1', delta: const [1.0, 0.0, 0.0], rotationAngleDegrees: 45.0);
      });
      expect(body.containsKey('rotation_axis'), isFalse);
      expect(body['rotation_angle_degrees'], 45.0);
    });

    test('clearRotationAxis sends rotation_axis: null (the backend removes it)', () async {
      final body = await sentBody((c) async {
        await c.updateMoveBodyFeature('part-1', 'mb-1', delta: const [1.0, 0.0, 0.0], clearRotationAxis: true, rotationAngleDegrees: 0.0);
      });
      expect(body.containsKey('rotation_axis'), isTrue);
      expect(body['rotation_axis'], isNull);
      expect(body['rotation_angle_degrees'], 0.0);
    });

    test('a picked axis is sent as it is, even beside clearRotationAxis', () async {
      final body = await sentBody((c) async {
        await c.updateMoveBodyFeature('part-1', 'mb-1', rotationAxis: const AxisRefDto(fixedAxis: 'z'), clearRotationAxis: true);
      });
      expect(body['rotation_axis'], containsPair('fixed_axis', 'z'));
    });
  });
}
