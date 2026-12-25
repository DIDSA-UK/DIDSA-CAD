import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config.dart';
import '../sketch3d/sketch_3d_state.dart';
import '../sketch3d/sketch_3d_steps.dart';
import 'document_api_client.dart' show InsertBeforeClient;
import 'sketch_api_client.dart' show ApiException, decodeOrUnreadable;

/// What the server answers to every call about a 3D sketch.
class Sketch3DAnswer {
  const Sketch3DAnswer({
    required this.id,
    required this.state,
    this.solved = true,
    this.freedoms = 0,
    this.freePointIds = const [],
    this.shared = const {},
    this.dropped = const [],
    this.made = const {},
    this.warnings = const [],
  });

  factory Sketch3DAnswer.fromJson(Map<String, dynamic> json) {
    List<String> strings(Object? v) => [for (final s in (v as List?) ?? const []) s as String];
    return Sketch3DAnswer(
      id: json['id'] as String,
      state: Sketch3DState.fromJson(json['state'] as Map<String, dynamic>),
      solved: json['solved'] as bool? ?? true,
      freedoms: json['freedoms'] as int? ?? 0,
      freePointIds: strings(json['free_point_ids']),
      shared: {
        for (final e in ((json['shared'] as Map<String, dynamic>?) ?? const {}).entries) e.key: (e.value as List).cast<int>().toList(),
      },
      dropped: strings(json['dropped']),
      made: {for (final e in ((json['made'] as Map<String, dynamic>?) ?? const {}).entries) int.parse(e.key): strings(e.value)},
      warnings: strings(json['warnings']),
    );
  }

  /// The feature's id.
  final String id;
  final Sketch3DState state;
  final bool solved;

  /// How many ways the sketch can still move, and which points do.
  final int freedoms;
  final List<String> freePointIds;

  /// For each point a number for x, y and z: equal numbers are one coordinate, and 0 cannot move.
  final Map<String, List<int>> shared;

  /// Inferred relations left out because the sketch implied them already.
  final List<String> dropped;

  /// The ids of what each step made, by the step's place in the list.
  final Map<int, List<String>> made;
  final List<String> warnings;
}

/// The server refused steps (422). Nothing was saved.
class Sketch3DRefused extends ApiException {
  Sketch3DRefused(super.message, {required Map<String, dynamic> detail}) : super(statusCode: 422, detail: detail);

  static const Set<String> types = {
    'invalid_step',
    'collapses_line',
    'already_implied',
    'cannot_solve',
    'sketch_too_large',
    'depends_on_this_feature',
  };

  String get type => detailType!;

  /// Which step is to blame, if one is.
  int? get index => detail!['index'] as int?;

  /// For `invalid_step`.
  String? get reason => detail!['reason'] as String?;

  /// For `collapses_line`.
  String? get lineId => detail!['line_id'] as String?;

  /// For `cannot_solve`: the relations and sizes that do not go together.
  List<String> get blamed => ((detail!['blamed'] as List?) ?? const []).cast<String>().toList();

  /// For an `already_implied` size: what it is now.
  double? get measured => (detail!['measured'] as num?)?.toDouble();

  /// A size of 0 was asked for: the relation that means the same can be offered.
  bool get wantsRelation => type == 'invalid_step' && reason == 'use_relation';

  /// Why, for the user.
  static String wordsFor(Map<String, dynamic> detail) => switch (detail['type']) {
        'invalid_step' when detail['reason'] == 'use_relation' => 'A size can not be 0. Use a relation instead',
        'invalid_step' => 'The server can not do that: ${detail['reason'] ?? 'the step is not valid'}',
        'collapses_line' => 'That would make a line vanish',
        'already_implied' => 'The sketch already fixes that',
        'cannot_solve' => 'That does not fit the other sizes and relations',
        'sketch_too_large' => 'A 3D sketch can have 1,000 lines at most',
        'depends_on_this_feature' => 'The sketch can not follow something that is built from it',
        _ => 'The server refused it',
      };
}

/// The calls under `/document/parts/{part_id}/sketch-3d-features`. Deleting uses the ordinary feature delete.
class Sketch3DApi {
  Sketch3DApi({http.Client? httpClient}) : _http = InsertBeforeClient(httpClient ?? http.Client());

  final InsertBeforeClient _http;

  /// Where a sketch made while the Part is rolled back goes: as `DocumentApiClient.insertBeforeProvider`.
  set insertBeforeProvider(String? Function(String partId)? provider) => _http.provider = provider;

  static Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        'X-API-Key': ApiConfig.apiKey,
        'X-Document-Session': ApiConfig.sessionId,
      };

  static Uri _uri(String partId, [String rest = '']) =>
      Uri.parse('${ApiConfig.baseUrl}/document/parts/${Uri.encodeComponent(partId)}/sketch-3d-features$rest');

  static String _feature(String id, [String rest = '']) => '/${Uri.encodeComponent(id)}$rest';

  /// Makes one; an empty one without [state].
  Future<Sketch3DAnswer> create(String partId, {Sketch3DState? state}) =>
      _send(() => _http.post(_uri(partId), headers: _headers, body: jsonEncode({if (state != null) 'state': state.toJson()})));

  Future<Sketch3DAnswer> get(String partId, String featureId) => _send(() => _http.get(_uri(partId, _feature(featureId)), headers: _headers));

  /// Does all of [steps] or none, then solves once. [dryRun]: answers without saving.
  Future<Sketch3DAnswer> edit(String partId, String featureId, List<Sketch3DStep> steps, {bool dryRun = false}) => _send(() => _http.post(
      _uri(partId, _feature(featureId, '/edit')),
      headers: _headers,
      body: jsonEncode({'steps': steps, 'dry_run': dryRun})));

  /// Puts a whole sketch back, for Undo and Cancel.
  Future<Sketch3DAnswer> putState(String partId, String featureId, Sketch3DState state) => _send(() =>
      _http.put(_uri(partId, _feature(featureId, '/state')), headers: _headers, body: jsonEncode({'state': state.toJson()})));

  void close() => _http.close();

  Future<Sketch3DAnswer> _send(Future<http.Response> Function() request) async {
    final http.Response response;
    try {
      response = await request().timeout(ApiConfig.documentRequestTimeout);
    } on Exception catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) throw _errorOf(response);
    return decodeOrUnreadable(response.body, (body) => Sketch3DAnswer.fromJson(body as Map<String, dynamic>),
        name: 'Sketch3DApi', statusCode: response.statusCode);
  }

  static ApiException _errorOf(http.Response response) {
    Object? detail;
    try {
      final body = jsonDecode(response.body);
      if (body is Map<String, dynamic>) detail = body['detail'];
    } on FormatException {
      // Not JSON: a proxy's page, say.
    }
    if (response.statusCode == 422 && detail is Map<String, dynamic> && Sketch3DRefused.types.contains(detail['type'])) {
      return Sketch3DRefused(Sketch3DRefused.wordsFor(detail), detail: detail);
    }
    final words = detail is String ? detail : detail is Map && detail['detail'] is String ? detail['detail'] : response.body;
    return ApiException('Server returned ${response.statusCode}: $words',
        statusCode: response.statusCode, detail: detail is Map<String, dynamic> ? detail : null);
  }
}
