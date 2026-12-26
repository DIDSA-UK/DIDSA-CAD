import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/api/document_api_client.dart' show BodyMeshDto;
import 'package:didsa_cad_client/config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

final String? liveServer = Platform.environment['DIDSA_LIVE_URL'];
final String liveKey = Platform.environment['DIDSA_LIVE_KEY'] ?? 'key';

/// A Part on a real server, made by plain calls.
class LivePart {
  LivePart(this._client);

  final http.Client _client;
  late final String id;

  static Future<void> configure() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({ApiConfig.serverUrlPrefKey: liveServer!, ApiConfig.apiKeyPrefKey: liveKey});
    await ApiConfig.load();
  }

  Future<http.Response> tried(String method, String path, [Object? body]) async {
    final r = http.Request(method, Uri.parse('$liveServer$path'))
      ..headers.addAll({'X-API-Key': liveKey, 'X-Document-Session': ApiConfig.sessionId, 'Content-Type': 'application/json'})
      ..body = body == null ? '' : jsonEncode(body);
    return http.Response.fromStream(await _client.send(r));
  }

  Future<dynamic> call(String method, String path, [Object? body]) async {
    final answer = await tried(method, path, body);
    expect(answer.statusCode, inInclusiveRange(200, 299), reason: '$method $path ${answer.body}');
    return answer.body.isEmpty ? null : jsonDecode(answer.body);
  }

  Future<dynamic> post(String feature, Object body) => call('POST', '/document/parts/$id/$feature', body);

  Future<void> start() async {
    await call('POST', '/document/new', {});
    id = (await call('POST', '/document/parts', {'name': 'p'}))['id'] as String;
  }

  /// A 2D sketch on XY, or on the [plane] feature, with a closed run of lines through [corners], and maybe a circle.
  Future<({String feature, String sketch, List<String> lines, String? circle})> outline(List<(num, num)> corners, {(num, num)? circle, num radius = 10, String? plane}) async {
    final made = await post('features/sketch', plane == null ? {'plane': 'XY'} : {'plane_feature_id': plane}), k = '/sketch/sketches/${made['sketch_id']}';
    Future<String> point((num, num) at) async => (await call('POST', '$k/points', {'x': at.$1, 'y': at.$2}))['id'] as String;
    final points = [for (final c in corners) await point(c)], lines = <String>[];
    for (var i = 0; i < points.length; i++) {
      final line = await call('POST', '$k/lines', {'start_point_id': points[i], 'end_point_id': points[(i + 1) % points.length]});
      lines.add(line['id'] as String);
    }
    final round = circle == null ? null : await call('POST', '$k/circles', {'center_point_id': await point(circle), 'radius': radius, 'angle': 0});
    return (feature: made['id'] as String, sketch: made['sketch_id'] as String, lines: lines, circle: round?['id'] as String?);
  }

  /// Gives the feature's id.
  Future<String> extrude(String sketchFeature, num height) async => (await post('extrude-features', {
        'sketch_feature_id': sketchFeature,
        'extrude_type': 'boss',
        'start_distance': 0,
        'end_distance': height,
      }))['id'] as String;

  Future<List<BodyMeshDto>> bodies() async =>
      [for (final b in await call('GET', '/document/parts/$id/mesh') as List) BodyMeshDto.fromJson(b as Map<String, dynamic>)];
}
