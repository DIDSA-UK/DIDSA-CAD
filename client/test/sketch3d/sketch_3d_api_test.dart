import 'dart:convert';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart' show ApiException;
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_steps.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vector_math/vector_math_64.dart';

void main() {
  final answer = {
    'id': 'f1',
    'type': 'sketch_3d',
    'state': {
      'points': [
        {'id': 'a', 'x': 1, 'y': 2.5, 'z': -3}
      ],
      'lines': [],
      'bends': [],
      'relations': [],
      'sizes': [],
    },
    'solved': true,
    'freedoms': 3,
    'free_point_ids': ['a'],
    'shared': {'a': [1, 0, 2]},
    'dropped': ['r1'],
    'made': {'0': ['p1', 'l1'], '10': []},
    'warnings': [
      {'type': 'lost_reference', 'id': 'r1'},
      {'type': 'cannot_solve', 'blamed': <String>[]},
      {'type': 'cannot_solve', 'blamed': ['s1'], 'line_id': 'l1'},
      {'type': 'bend_removed', 'point_id': 'a'},
      {'type': 'relation_narrowed', 'id': 'r2', 'axes': 'y'},
    ],
    'locked': false,
    'produces': 'sketch',
    'has_lost_reference': true,
    'lost_references': ['state.relations[0].part.vertex'],
    'reference_reasons': {'state.relations[0].part.vertex': 'gone'},
  };

  late List<http.Request> sent;
  Sketch3DApi api(int status, Object body) {
    sent = [];
    return Sketch3DApi(httpClient: MockClient((r) async {
      sent.add(r);
      return http.Response(body is String ? body : jsonEncode(body), status);
    }));
  }

  Object? body() => jsonDecode(sent.single.body);

  test('the four calls', () async {
    var a = api(200, answer);
    await a.create('p 1');
    expect(sent.single.method, 'POST');
    expect(sent.single.url.path, endsWith('/document/parts/p%201/sketch-3d-features'));
    expect(body(), isEmpty);
    expect(sent.single.headers.keys, containsAll(['X-API-Key', 'X-Document-Session']));

    a = api(200, answer);
    await a.get('p1', 'f1');
    expect(sent.single.method, 'GET');
    expect(sent.single.url.path, endsWith('/document/parts/p1/sketch-3d-features/f1'));

    a = api(200, answer);
    await a.edit('p1', 'f1', [addPoint('a', Vector3(1, 2, 3))], dryRun: true);
    expect(sent.single.method, 'POST');
    expect(sent.single.url.path, endsWith('/sketch-3d-features/f1/edit'));
    expect(body(), {
      'steps': [
        {'op': 'add_point', 'id': 'a', 'x': 1.0, 'y': 2.0, 'z': 3.0}
      ],
      'dry_run': true,
    });

    a = api(200, answer);
    await a.putState('p1', 'f1', Sketch3DState());
    expect(sent.single.method, 'PUT');
    expect(sent.single.url.path, endsWith('/sketch-3d-features/f1/state'));
    expect(body(), {'state': Sketch3DState().toJson()});
  });

  test('the answer', () async {
    final got = await api(200, answer).get('p1', 'f1');
    expect(got.id, 'f1');
    expect(got.state.points.single.at, Vector3(1, 2.5, -3));
    expect(got.solved, isTrue);
    expect(got.freedoms, 3);
    expect(got.freePointIds, ['a']);
    expect(got.shared, {'a': [1, 0, 2]});
    expect(got.dropped, ['r1']);
    expect(got.made, {0: ['p1', 'l1'], 10: isEmpty});
    expect([for (final w in got.warnings) w.type], ['lost_reference', 'cannot_solve', 'cannot_solve', 'bend_removed', 'relation_narrowed']);
    expect(got.warnings[0].id, 'r1');
    expect(got.warnings[2].lineId, 'l1');
    expect(got.warnings[2].blamed, ['s1']);
    expect(got.warnings[3].pointId, 'a');
    expect(got.warnings[4].axes, 'y');
    for (final w in got.warnings) {
      expect(w.words, isNot(contains('_')));
    }
    expect({for (final w in got.warnings) w.words}, hasLength(5));
  });

  test('a new sketch goes in where the Part is rolled back to; an edit does not say so', () async {
    var a = api(200, answer)..insertBeforeProvider = (part) => 'x$part';
    await a.create('p1');
    expect(sent.single.url.queryParameters, {'insert_before': 'xp1'});
    a = api(200, answer)..insertBeforeProvider = (part) => 'x$part';
    await a.edit('p1', 'f1', []);
    expect(sent.single.url.queryParameters, isEmpty);
  });

  test('each refusal, with what it carries', () async {
    Future<Sketch3DRefused> refused(Map<String, dynamic> detail) async {
      try {
        await api(422, {'detail': detail}).edit('p1', 'f1', []);
      } on Sketch3DRefused catch (e) {
        expect(e.statusCode, 422);
        expect(e.type, detail['type']);
        return e;
      }
      fail('not refused');
    }

    final zero = await refused({'type': 'invalid_step', 'index': 2, 'reason': 'use_relation'});
    expect(zero.wantsRelation, isTrue);
    expect(zero.index, 2);
    expect(zero.message, 'A size can not be 0. Use a relation instead');
    expect((await refused({'type': 'invalid_step', 'index': 0, 'reason': 'unknown_id'})).message, 'The server can not do that: unknown_id');
    expect((await refused({'type': 'collapses_line', 'index': 1, 'line_id': 'l1'})).lineId, 'l1');
    final implied = await refused({'type': 'already_implied', 'index': 0, 'measured': 1200});
    expect(implied.measured, 1200.0);
    expect(implied.message, 'The sketch already fixes that');
    final cannot = await refused({'type': 'cannot_solve', 'blamed': ['r1', 's1']});
    expect(cannot.index, isNull);
    expect(cannot.blamed, ['r1', 's1']);
    final nobody = await refused({'type': 'cannot_solve', 'blamed': <String>[]});
    expect(nobody.message, isNot(cannot.message));
    expect((await refused({'type': 'invalid_step', 'index': 0, 'reason': 'line_over_line'})).message, 'There is a line there already');
    expect((await refused({'type': 'sketch_too_large'})).blamed, isEmpty);
    expect((await refused({'type': 'depends_on_this_feature', 'index': 3})).message, contains('built from it'));
    expect(Sketch3DRefused.types, hasLength(6));
  });

  test('other failures', () async {
    Future<ApiException> fails(Sketch3DApi a) async {
      try {
        await a.get('p1', 'f1');
      } on ApiException catch (e) {
        expect(e, isNot(isA<Sketch3DRefused>()));
        return e;
      }
      fail('did not fail');
    }

    final gone = await fails(api(404, {'detail': 'No such feature'}));
    expect(gone.statusCode, 404);
    expect(gone.message, contains('No such feature'));
    expect((await fails(api(422, {'detail': [{'loc': ['body']}]}))).statusCode, 422);
    expect((await fails(api(502, '<html>'))).statusCode, 502);
    expect((await fails(api(200, 'not json'))).message, ApiException.unreadableAnswerMessage);
    final offline = await fails(Sketch3DApi(httpClient: MockClient((_) async => throw http.ClientException('no route'))));
    expect(offline.statusCode, isNull);
  });

  test('a path along a line of a 3D sketch', () {
    final a = PathRefDto.sketch3DLine(featureId: 'f1', lineId: 'l1');
    expect(a.toJson(), {'sketch_3d_feature_id': 'f1', 'sketch_3d_line_id': 'l1'});
    final b = PathRefDto.fromJson(a.toJson());
    expect(b, a);
    expect(b.hashCode, a.hashCode);
    expect(PathRefDto.sketch3DLine(featureId: 'f1', lineId: 'l2'), isNot(a));
    expect(PathRefDto.sketch3DLine(featureId: 'f2', lineId: 'l1'), isNot(a));
    expect(PathRefDto.curveFeature('c').toJson(), {'curve_feature_id': 'c'});
  });
}
