import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:vector_math/vector_math.dart' as vm;

import '../config.dart';
import '../fabrication/cut_list.dart';
import '../fabrication/fabrication_state.dart';
import '../fabrication/section_catalogue.dart';
import 'document_api_client.dart' show InsertBeforeClient;
import 'sketch_api_client.dart' show ApiException, decodeOrUnreadable;

/// The outline of a section, for its drawing: closed loops of lines and arcs in mm, the middle of its box at 0,0, y up.
class SectionOutline {
  const SectionOutline({required this.loops, required this.kgPerMSteel, required this.centroid, required this.anchors, this.own});

  factory SectionOutline.fromJson(Map<String, dynamic> json) {
    vm.Vector2 point(Object? v) => vm.Vector2(((v as List)[0] as num).toDouble(), (v[1] as num).toDouble());
    return SectionOutline(
      loops: [
        for (final loop in json['loops'] as List)
          [
            for (final piece in (loop as List).cast<Map<String, dynamic>>())
              (start: point(piece['start']), end: point(piece['end']), mid: piece['mid'] == null ? null : point(piece['mid'])),
          ],
      ],
      kgPerMSteel: (json['kg_m_steel'] as num).toDouble(),
      centroid: point(json['centroid']),
      anchors: {for (final e in (json['anchors'] as Map).entries) e.key as String: point(e.value)},
      own: json['origin'] == null ? null : {'loops': json['loops'], 'origin': json['origin']},
    );
  }

  /// `mid`: half way along an arc; null for a straight line.
  final List<List<({vm.Vector2 start, vm.Vector2 end, vm.Vector2? mid})>> loops;

  /// At 7850 kg/m³.
  final double kgPerMSteel;
  final vm.Vector2 centroid;

  /// Where the line can run: `1` to `9`, `centroid`, and `origin` of a section the user drew.
  final Map<String, vm.Vector2> anchors;

  /// What to keep of a section made from a sketch or a plan (`SteelSection.outline`); null for any other answer.
  final Map<String, dynamic>? own;
}

/// The server refused a fabrication or a section (422). Nothing was saved.
class FabricationRefused extends ApiException {
  FabricationRefused(super.message, {required Map<String, dynamic> detail}) : super(statusCode: 422, detail: detail);

  static const Set<String> types = {
    'invalid_section',
    'invalid_joint',
    'invalid_state',
    'not_a_straight_line',
    'depends_on_this_feature',
    'no_lines',
    'line_missing',
    'fabrication_failed',
    'cut_list_failed',
  };

  String get type => detailType!;

  /// The [FrameSource] that is to blame, if one is.
  String? get sourceId => detail!['source_id'] as String?;

  /// Why, for the user.
  static String wordsFor(Map<String, dynamic> detail) => switch (detail['type']) {
        'invalid_section' || 'invalid_joint' || 'invalid_state' when detail['reason'] is String => detail['reason'] as String,
        'invalid_section' => 'That section can not be made',
        'not_a_straight_line' => 'A member needs a straight line',
        'depends_on_this_feature' => 'The frame can not use something that is built from it',
        'no_lines' => 'A frame needs a line',
        'line_missing' => 'That line is not in the part at this point of its history',
        'fabrication_failed' => 'The server could not make a member there',
        'cut_list_failed' => 'The part can not be built, so there is no cut list',
        _ => 'The server refused it',
      };
}

/// The calls about fabrications and their sections. Deleting uses the ordinary feature delete.
class FabricationApi {
  FabricationApi({http.Client? httpClient}) : _http = InsertBeforeClient(httpClient ?? http.Client());

  final InsertBeforeClient _http;

  /// Where a fabrication made while the Part is rolled back goes: as `DocumentApiClient.insertBeforeProvider`.
  set insertBeforeProvider(String? Function(String partId)? provider) => _http.provider = provider;

  static Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        'X-API-Key': ApiConfig.apiKey,
        'X-Document-Session': ApiConfig.sessionId,
      };

  static Uri _uri(String partId, [String rest = '']) =>
      Uri.parse('${ApiConfig.baseUrl}/document/parts/${Uri.encodeComponent(partId)}/fabrication-features$rest');

  static String _feature(String id, [String rest = '']) => '/${Uri.encodeComponent(id)}$rest';

  static FabricationAnswer _answer(Object? body) => FabricationAnswer(body as Map<String, dynamic>);

  /// [insertBefore]: the feature it goes before, if not at the end.
  Future<FabricationAnswer> create(String partId, FabricationState state, {String? insertBefore}) =>
      _send(() => _http.post(_uri(partId).replace(queryParameters: insertBefore == null ? null : {'insert_before': insertBefore}), headers: _headers, body: jsonEncode({'state': state.json})), _answer);

  Future<FabricationAnswer> get(String partId, String featureId) =>
      _send(() => _http.get(_uri(partId, _feature(featureId)), headers: _headers), _answer);

  /// Puts a whole fabrication in the place of the one that is there: how it is changed, and how Undo and Cancel work. The answer has no
  /// numbers of the cut list: they would cost a build of all that comes after the frame, at every tap.
  Future<FabricationAnswer> putState(String partId, String featureId, FabricationState state) => _send(
      () => _http.put(_uri(partId, _feature(featureId, '/state')),
          headers: _headers, body: jsonEncode({'state': state.json, 'numbered': false})),
      _answer);

  /// The ways to make the corner where [ends] meet. None when they do not meet any more.
  Future<List<JointOption>> jointOptions(String partId, String featureId, List<String> ends) => _send(
      () => _http.post(_uri(partId, _feature(featureId, '/joint-options')), headers: _headers, body: jsonEncode({'ends': ends})),
      (body) => [for (final o in body as List) JointOption(o as Map<String, dynamic>)]);

  static Uri _cutList(String partId, [String rest = '']) =>
      Uri.parse('${ApiConfig.baseUrl}/document/parts/${Uri.encodeComponent(partId)}/cut-list$rest');

  /// Over every fabrication of the part.
  Future<CutList> cutList(String partId, BuyingSettings buying) => _send(
      () => _http.post(_cutList(partId), headers: _headers, body: jsonEncode(buying.toJson())),
      (body) => CutList.fromJson(body as Map<String, dynamic>));

  /// The same as a CSV file, ready to be saved.
  Future<Uint8List> cutListFile(String partId, BuyingSettings buying) async {
    final response = await _asked(() => _http.post(_cutList(partId, '.csv'), headers: _headers, body: jsonEncode(buying.toJson())));
    return response.bodyBytes;
  }

  SectionCatalogue? _catalogue;
  String? _catalogueFrom;

  /// The sections the server knows. They do not change while it runs, so they are asked for once.
  Future<SectionCatalogue> sections() async {
    final held = _catalogue;
    if (held != null && _catalogueFrom == ApiConfig.baseUrl) return held;
    final from = ApiConfig.baseUrl;
    final catalogue = await _send(() => _http.get(Uri.parse('$from/document/sections'), headers: _headers),
        (body) => SectionCatalogue.fromJson(body as Map<String, dynamic>));
    _catalogueFrom = from;
    return _catalogue = catalogue;
  }

  /// Throws a [FabricationRefused] with the reason when no section has these [dims]. [own]: the outline of a section that was drawn, of
  /// shape `own`, which has no dims.
  Future<SectionOutline> outline(String shape, Map<String, double> dims, {Map<String, dynamic>? own}) =>
      _section('outline', {'shape': shape, 'dims': dims, if (own != null) 'outline': own});

  /// A closed sketch of the part as a section ([SectionOutline.own] is what to keep of it). The part is not changed. Throws a
  /// [FabricationRefused] that says why a sketch is no section.
  Future<SectionOutline> outlineFromSketch(String partId, String sketchFeatureId) =>
      _section('from-sketch', {'part_id': partId, 'sketch_feature_id': sketchFeatureId});

  /// The same for the one sketch of an AI's plan.
  Future<SectionOutline> outlineFromPlan(Map<String, dynamic> plan) => _section('from-plan', plan);

  Future<SectionOutline> _section(String path, Map<String, dynamic> body) => _send(
      () => _http.post(Uri.parse('${ApiConfig.baseUrl}/document/sections/$path'), headers: _headers, body: jsonEncode(body)),
      (body) => SectionOutline.fromJson(body as Map<String, dynamic>));

  void close() => _http.close();

  Future<T> _send<T>(Future<http.Response> Function() request, T Function(Object? body) read) async {
    final response = await _asked(request);
    return decodeOrUnreadable(response.body, read, name: 'FabricationApi', statusCode: response.statusCode);
  }

  static Future<http.Response> _asked(Future<http.Response> Function() request) async {
    final http.Response response;
    try {
      response = await request().timeout(ApiConfig.documentRequestTimeout);
    } on Exception catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) throw _errorOf(response);
    return response;
  }

  static ApiException _errorOf(http.Response response) {
    Object? detail;
    try {
      final body = jsonDecode(response.body);
      if (body is Map<String, dynamic>) detail = body['detail'];
    } on FormatException {
      // Not JSON: a proxy's page, say.
    }
    if (response.statusCode == 422 && detail is Map<String, dynamic> && FabricationRefused.types.contains(detail['type'])) {
      return FabricationRefused(FabricationRefused.wordsFor(detail), detail: detail);
    }
    final words = detail is String ? detail : detail is Map && detail['detail'] is String ? detail['detail'] : response.body;
    return ApiException('Server returned ${response.statusCode}: $words',
        statusCode: response.statusCode, detail: detail is Map<String, dynamic> ? detail : null);
  }
}
