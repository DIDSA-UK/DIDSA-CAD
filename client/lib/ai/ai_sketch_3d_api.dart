/// The one call the AI plan translator needs for a `sketch_3d` step: the server builds the sketch from the step itself, the same way
/// its dry run checked it. Apart from `lib/api/sketch_3d_api.dart`, which is the screen's.
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../api/sketch_api_client.dart' show ApiException, decodeOrUnreadable;
import '../config.dart';

class AiSketch3DApi {
  AiSketch3DApi({http.Client? httpClient}) : _http = httpClient ?? http.Client();

  final http.Client _http;

  /// Makes the 3D sketch feature of the plan step [step] and answers its id.
  Future<String> create(String partId, Map<String, dynamic> step) async {
    final uri = Uri.parse('${ApiConfig.baseUrl}/document/parts/${Uri.encodeComponent(partId)}/ai-sketch-3d-features');
    final http.Response response;
    try {
      response = await _http
          .post(uri,
              headers: {
                'Content-Type': 'application/json',
                'X-API-Key': ApiConfig.apiKey,
                'X-Document-Session': ApiConfig.sessionId,
              },
              body: jsonEncode(step))
          .timeout(ApiConfig.documentRequestTimeout);
    } on Exception catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      Object? detail;
      try {
        detail = (jsonDecode(response.body) as Map<String, dynamic>)['detail'];
      } catch (_) {
        // Not the server's JSON: a proxy's page, say.
      }
      final words = detail is Map ? detail['message'] ?? detail['type'] : detail ?? response.body;
      throw ApiException('Server returned ${response.statusCode}: $words',
          statusCode: response.statusCode, detail: detail is Map<String, dynamic> ? detail : null);
    }
    return decodeOrUnreadable(response.body, (body) => (body as Map<String, dynamic>)['id'] as String,
        name: 'AiSketch3DApi', statusCode: response.statusCode);
  }
}
