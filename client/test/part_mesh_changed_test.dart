import 'dart:async';
import 'dart:convert';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/part_mesh_store.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart' show ApiException;
import 'package:didsa_cad_client/config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Brief M of docs/fabrications-worker-briefs.md: `getPartMesh` asks a server that lists `mesh.changed` only for the meshes it does not hold.

/// A server with one part's bodies. [sizes] is what each body's mesh depends on, and so its key.
class _Server {
  _Server({this.features = const ['mesh.changed'], this.keys = true});

  List<String> features;
  bool keys;
  bool takesPost = true;
  bool healthFails = false;
  Map<String, double> sizes = {'a': 1, 'b': 2};
  Set<String> hidden = {};
  final List<http.Request> meshRequests = [];
  int healthRequests = 0;

  /// The keys whose meshes the last answer held.
  List<String> sent = [];

  /// Set: an answer waits for it.
  Completer<void>? hold;

  late final DocumentApiClient api = DocumentApiClient(httpClient: MockClient(_answer));

  http.Response _json(Object body, [int status = 200]) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

  Future<http.Response> _answer(http.Request request) async {
    if (request.url.path.endsWith('/health')) {
      healthRequests++;
      return healthFails ? _json({}, 500) : _json({'status': 'ok', 'api_features': features});
    }
    if (request.url.path.endsWith('/import/native')) return _json({'part_ids': <String>[], 'warnings': <String>[]});
    meshRequests.add(request);
    if (request.method == 'POST' && !takesPost) return _json({'detail': 'Method Not Allowed'}, 405);
    final known = request.method == 'POST' ? ((jsonDecode(request.body) as Map)['known'] as List).cast<String>() : const <String>[];
    sent = [];
    final body = [
      for (final MapEntry(key: id, value: size) in sizes.entries)
        {
          'body_id': id,
          'source': 'computed',
          'hidden': hidden.contains(id),
          'mesh': keys && known.contains('key-$size') ? null : _mesh(size),
          if (keys) 'mesh_key': 'key-$size',
        },
    ];
    await hold?.future;
    return _json(body);
  }

  Map<String, dynamic> _mesh(double size) {
    sent.add('key-$size');
    return {
      'vertices': [
        [0.0, 0.0, 0.0],
        [size, 0.0, 0.0],
        [0.0, size, 0.0],
      ],
      'normals': [
        for (var i = 0; i < 3; i++) [0.0, 0.0, 1.0],
      ],
      'triangle_indices': [
        [0, 1, 2],
      ],
    };
  }

  String get lastMethod => meshRequests.last.method;
  Map<String, dynamic> get lastBody => jsonDecode(meshRequests.last.body) as Map<String, dynamic>;
}

Future<void> _useServer(String url) async {
  SharedPreferences.setMockInitialValues({ApiConfig.serverUrlPrefKey: url, ApiConfig.apiKeyPrefKey: 'k'});
  await ApiConfig.load();
}

void main() {
  setUp(() => _useServer('http://one'));

  test('the first time everything is asked for by GET, and then only what changed', () async {
    final server = _Server();
    final first = await server.api.getPartMesh('p');
    expect((server.lastMethod, server.healthRequests), ('GET', 0));

    server.sizes['b'] = 5;
    final second = await server.api.getPartMesh('p');
    expect(server.lastMethod, 'POST');
    expect(server.lastBody['known'], unorderedEquals(['key-1.0', 'key-2.0']));
    expect(server.sent, ['key-5.0']);
    expect(second.map((b) => b.bodyId), ['a', 'b']);
    expect(identical(second[0].mesh, first[0].mesh), isTrue);
    expect(second[1].mesh.vertices[1][0], 5);
    // The rest is new each time.
    expect(identical(second[0], first[0]), isFalse);

    // Undone: what an earlier answer held is still here.
    server.sizes['b'] = 2;
    final third = await server.api.getPartMesh('p');
    expect(server.sent, isEmpty);
    expect(identical(third[1].mesh, first[1].mesh), isTrue);
    expect(server.healthRequests, 1);
  });

  test('a body hidden, renamed or gone with its mesh unchanged is taken from the newest answer', () async {
    final server = _Server();
    final first = await server.api.getPartMesh('p');
    server
      ..hidden = {'a'}
      ..sizes = {'a': 1, 'other': 2};
    final second = await server.api.getPartMesh('p');
    expect(server.sent, isEmpty);
    expect([for (final b in second) (b.bodyId, b.hidden)], [('a', true), ('other', false)]);
    expect(identical(second[0].mesh, first[0].mesh) && identical(second[1].mesh, first[1].mesh), isTrue);
    server.sizes = {'a': 1};
    expect((await server.api.getPartMesh('p')).map((b) => b.bodyId), ['a']);
  });

  test('POST carries what GET does', () async {
    final server = _Server();
    Future<void> ask() => server.api
        .getPartMesh('p', hiddenFeatureIds: ['h'], rollbackExcludedFeatureIds: ['r', 's'], meshQuality: 0.25, tier: 'coarse');
    await ask();
    expect(server.meshRequests.last.url.queryParametersAll, {
      'hidden_feature_ids': ['h'],
      'rollback_excluded_feature_ids': ['r', 's'],
      'quality': ['0.25'],
      'tier': ['coarse'],
    });
    await ask();
    expect(server.lastBody..remove('known'), {
      'hidden_feature_ids': ['h'],
      'rollback_excluded_feature_ids': ['r', 's'],
      'quality': 0.25,
      'tier': 'coarse',
    });
    expect(server.meshRequests.last.url.hasQuery, isFalse);
  });

  test('a server without the feature is asked by GET, as before', () async {
    final old = _Server(features: const ['sketch_3d'], keys: false);
    final first = await old.api.getPartMesh('p');
    final second = await old.api.getPartMesh('p');
    expect(old.meshRequests.map((r) => r.method), ['GET', 'GET']);
    expect(old.healthRequests, 0); // it sent no keys, so there is nothing to ask about
    expect(identical(second[0].mesh, first[0].mesh), isFalse);

    // One that sends keys but does not list it (the list is what counts). An unchanged mesh is still the same object.
    final odd = _Server(features: const []);
    final third = await odd.api.getPartMesh('p');
    final fourth = await odd.api.getPartMesh('p');
    expect(odd.meshRequests.map((r) => r.method), ['GET', 'GET']);
    expect(identical(fourth[0].mesh, third[0].mesh), isTrue);
  });

  test('when the server does not say what it can do, GET is used and it is asked again', () async {
    final server = _Server()..healthFails = true;
    await server.api.getPartMesh('p');
    await server.api.getPartMesh('p');
    expect(server.lastMethod, 'GET');
    server.healthFails = false;
    await server.api.getPartMesh('p');
    expect(server.lastMethod, 'POST');
  });

  test('an older server started at the same address refuses POST and is asked by GET', () async {
    final server = _Server();
    await server.api.getPartMesh('p');
    await server.api.getPartMesh('p');
    server
      ..takesPost = false
      ..keys = false
      ..features = const [];
    final bodies = await server.api.getPartMesh('p');
    expect(bodies, hasLength(2));
    expect(server.meshRequests.map((r) => r.method), ['GET', 'POST', 'POST', 'GET']);
  });

  test('another failure of POST is the failure of the call', () async {
    final server = _Server();
    await server.api.getPartMesh('p');
    await server.api.getPartMesh('p');
    server.sizes = {'a': double.nan}; // jsonEncode fails, as a server's 500 would
    await expectLater(server.api.getPartMesh('p'), throwsA(anything));
    expect(server.meshRequests.map((r) => r.method), ['GET', 'POST', 'POST']);
  });

  test('a mesh that is neither sent nor held is an answer that cannot be read', () async {
    final api = DocumentApiClient(
      httpClient: MockClient((_) async => http.Response(
            jsonEncode([
              {'body_id': 'a', 'source': 'computed', 'mesh': null, 'mesh_key': 'unknown'},
            ]),
            200,
          )),
    );
    await expectLater(api.getPartMesh('p'), throwsA(isA<ApiException>()));
  });

  test('another part, another server and another document start empty', () async {
    final server = _Server();
    Future<String> next(String part) async {
      await server.api.getPartMesh(part);
      return server.lastMethod;
    }

    expect(await next('p'), 'GET');
    expect(await next('p'), 'POST');
    expect(await next('q'), 'GET');
    expect(await next('p'), 'GET');
    expect(await next('p'), 'POST');
    await _useServer('http://two');
    expect(await next('p'), 'GET');
    expect(await next('p'), 'POST');
    expect(server.healthRequests, 2);
    try {
      await server.api.importNative({});
    } on ApiException {
      // The stand-in's answer need not be a whole one.
    }
    expect(await next('p'), 'GET');
  });

  test('only the last few answers are kept', () async {
    final server = _Server();
    for (var i = 0; i < 10; i++) {
      server.sizes = {'a': 100.0 + i};
      await server.api.getPartMesh('p');
    }
    expect(server.lastBody['known'], ['key-105.0', 'key-106.0', 'key-107.0', 'key-108.0']);
  });

  group('beside the newest answer, old meshes are kept up to a size:', () {
    BodyMeshDto body(String id, String key, int triangles, {String source = 'computed'}) => BodyMeshDto(
          bodyId: id,
          source: source,
          meshKey: key,
          mesh: MeshDto(vertices: const [], normals: const [], triangleIndices: List.filled(triangles, const [0, 1, 2])),
        );
    late PartMeshStore store;
    setUp(() => store = PartMeshStore()..at('p'));

    test('a very big body does not leave its old meshes behind, whatever its id, and small ones do', () {
      for (var i = 0; i < 4; i++) {
        store.keep('p', [body('same', 'same', 500000), body('big-$i', 'big-$i', 500000), body('small', 'small-$i', 10)]);
      }
      expect(store.at('p').keys, unorderedEquals(['same', 'big-3', 'small-0', 'small-1', 'small-2', 'small-3']));
    });

    test('the oldest go first', () {
      for (var i = 0; i < 4; i++) {
        store.keep('p', [body('a', 'a-$i', 70000)]);
      }
      expect(store.at('p').keys, unorderedEquals(['a-1', 'a-2', 'a-3']));
    });

    test('a mesh that is another body\'s now stays', () {
      store
        ..keep('p', [body('F#0', 'K', 500000)])
        ..keep('p', [body('F#0', 'Q', 10), body('F#1', 'K', 500000)])
        ..keep('p', [body('F#0', 'P', 10), body('F#1', 'K', 500000)]);
      expect(store.at('p').keys, unorderedEquals(['K', 'Q', 'P']));
    });

    test('coarse stand-ins, or none of them, do not make the whole answer an old one', () {
      store
        ..keep('p', [body('a', 'a', 500000), body('gear', 'gear', 500000)])
        ..keep('p', [body('gear', 'gear-coarse', 10, source: 'coarse')])
        ..keep('p', []);
      expect(store.at('p').keys, unorderedEquals(['a', 'gear', 'gear-coarse']));
    });
  });

  test('an answer finds the meshes it was asked without, whatever came in between', () async {
    final server = _Server();
    final first = await server.api.getPartMesh('p');
    await server.api.getPartMesh('p');
    final hold = server.hold = Completer<void>();
    final slow = server.api.getPartMesh('p');
    await pumpEventQueue();
    server.hold = null;
    for (var i = 0; i < 6; i++) {
      server.sizes = {'a': 100.0 + i};
      await server.api.getPartMesh('p');
    }
    await server.api.getPartMesh('q');
    hold.complete();
    expect(identical((await slow)[0].mesh, first[0].mesh), isTrue);
    // It was for the part before, so nothing of it is kept for this one.
    server.sizes = {'a': 1};
    await server.api.getPartMesh('q');
    expect(server.lastBody['known'], ['key-105.0']);
  });
}
