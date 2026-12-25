import 'dart:async';
import 'dart:convert';

import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_steps.dart';
import 'package:http/http.dart' as http;
import 'package:vector_math/vector_math_64.dart' show Vector3;

import 'fake_sketch_server.dart';

http.Response json(Object? body, [int status = 200]) => http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

/// The 3D sketches of one Part over HTTP, on [FakeSketchServer].
class FakeSketchHttp {
  final Map<String, FakeSketchServer> sketches = {};
  int _made = 0;

  /// Every call that changes something: `create`, `edit`, `state`.
  final List<String> calls = [];

  /// The warnings of every answer.
  List<Map<String, dynamic>> warnings = [];

  /// Every step of every `edit`.
  final List<Sketch3DStep> steps = [];

  /// The fake itself went wrong.
  String? broken;

  /// Answers `edit`, `state` and `get` in place of the server: null does as usual.
  Future<http.Response?> Function(String call)? before;

  FakeSketchServer add([Sketch3DState? state]) => sketches['s${++_made}'] = FakeSketchServer(state, parts, true);

  /// As [FakeSketchServer.parts], for the sketches made after this.
  Map<String, List<Vector3>> parts = const {};

  Map<String, dynamic> feature(String id, {Map<int, List<String>> made = const {}}) => {
        'type': 'sketch_3d',
        'id': id,
        'state': sketches[id]!.state.toJson(),
        'solved': true,
        'freedoms': sketches[id]!.freedoms,
        'free_point_ids': sketches[id]!.freePoints,
        'shared': sketches[id]!.shared,
        'dropped': <String>[],
        'made': {for (final e in made.entries) '${e.key}': e.value},
        'warnings': warnings,
        'locked': false,
        'produces': 'sketch',
      };

  static final RegExp _path = RegExp(r'^/document/parts/[^/]+/sketch-3d-features(?:/([^/]+)(?:/(edit|state))?)?$');

  /// Null when the request is not about a 3D sketch.
  Future<http.Response?> handle(http.Request request) async {
    final match = _path.firstMatch(request.url.path);
    if (match == null) return null;
    final id = match.group(1), what = match.group(2);
    final body = request.body.isEmpty ? const <String, dynamic>{} : jsonDecode(request.body) as Map<String, dynamic>;
    if (id == null) {
      calls.add('create');
      add(body['state'] == null ? null : Sketch3DState.fromJson(body['state'] as Map<String, dynamic>));
      return json(feature('s$_made'));
    }
    final sketch = sketches[id];
    if (sketch == null) return json({'detail': 'Unknown feature'}, 404);
    if (what == null) return await before?.call('get') ?? json(feature(id));
    calls.add(what);
    if (what == 'edit') steps.addAll((body['steps'] as List).cast());
    if (await before?.call(what) case final instead?) return instead;
    if (what == 'state') {
      sketch.state = Sketch3DState.fromJson(body['state'] as Map<String, dynamic>);
      return json(feature(id));
    }
    try {
      final (state: _, :made) = sketch.edit([for (final s in body['steps'] as List) s as Sketch3DStep]);
      return json(feature(id, made: made));
    } on Refused catch (e) {
      return json({'detail': {'type': e.type, 'detail': e.why, ...e.more}}, 422);
    } on Object catch (e, at) {
      // The app would only say that the server can not be reached.
      broken = '$e\n$at';
      rethrow;
    }
  }
}
