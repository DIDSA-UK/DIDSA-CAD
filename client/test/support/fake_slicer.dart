// A made-up slicing server for the slicer tests. Its printers, filaments and numbers are invented: nothing here comes from a real one.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/slicer/saved_prints.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:didsa_cad_client/storage/desktop_storage_service.dart';
import 'package:didsa_cad_client/storage/storage_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const testedName = 'Creality Ender-3 V2 Neo 0.4 nozzle';

List<List<double>> circle(double radius, {int corners = 36}) => [
      for (var i = 0; i < corners; i++) [radius * math.cos(2 * math.pi * i / corners), radius * math.sin(2 * math.pi * i / corners)],
    ];

class FakeSlicer {
  /// The printers, by id: `square` first in the server's list on purpose, so that the tested one has to be moved up.
  final Map<String, Map<String, dynamic>> printers = {
    'square': _printer('square', 'Acme Boxy 0.6 nozzle', nozzle: 0.6, outline: [[0, 0], [300, 0], [300, 200], [0, 200]], excluded: [[[0, 0], [20, 0], [20, 30], [0, 30]]]),
    'tested': _printer('tested', testedName, maker: 'Creality', outline: [[0, 0], [200, 0], [200, 200], [0, 200]]),
    'round': _printer('round', 'Acme Disc 0.4 nozzle', outline: circle(100)),
  };
  final Map<String, bool> checked = {'square': false, 'tested': true, 'round': true};

  Map<String, List<Map<String, dynamic>>> filaments = {
    'square': [_filament('petg-b', 'Generic PETG', 'PETG', 225, 255)],
    'tested': [_filament('abs', 'Acme ABS', 'ABS', 230, 250), _filament('pla', 'Creality Generic PLA', 'PLA', 185, 235), _filament('petg', 'Creality Generic PETG', 'PETG', 225, 255)],
    'round': [_filament('pla-x', 'Acme Silk PLA', 'PLA', 185, 235), _filament('pla', 'Generic PLA', 'PLA', 185, 235)],
  };

  /// What `more` of the defaults gives: every kind of setting there is, for a server that has them.
  Map<String, Object> more = {};

  /// The printers and filaments of the user's own that were sent, whole.
  final List<Map<String, dynamic>> own = [];

  bool installed = true;
  List<String> features = ['slicer', kSendFeature, kModelFilesFeature];

  /// The design open on the server, by its session and part id: `session|part`, and in it every solid, by its path and id: `a/b|body`.
  String openDesign = 'session|design';
  final Map<String, DesignBody> design = {};

  /// Every session the bodies were asked for in, with what was asked.
  final List<(String?, List<String>)> asked = [];

  /// The most plastic a second, as the defaults give it. Null: an older server.
  double? maxFlow = 12;

  /// The answer to `/orient`.
  List<Map<String, dynamic>> waysUp = [];

  /// What a slice of an order comes to, instead of [seconds] and [supportsNeeded].
  ({int seconds, bool supportsNeeded}) Function(Map<String, dynamic> order)? sliced;

  /// Why an order cannot be sliced: a code for its job to end with, or null.
  String? Function(Map<String, dynamic> order)? fails;

  /// Somebody else's jobs wait: those in the background do not get their turn.
  bool busy = false;
  final List<String> hurried = [];
  bool supportsNeeded = false;
  String check = 'passed';
  int seconds = 9600;

  /// How many times a job answers "running" before it is done.
  int runsFor = 0;
  List<int> gcode = utf8.encode('; made up\nG28\n');

  /// Answers to give instead, once each, in order: keyed by `METHOD /path` with ids left out (`GET /jobs/*`).
  final Map<String, List<http.Response>> instead = {};

  /// Answers held back until they are completed, keyed the same way.
  final Map<String, Future<void>> hold = {};

  /// Every request, as `METHOD /path`.
  final List<String> calls = [];
  final List<Uint8List> models = [];
  final List<Map<String, dynamic>> orders = [];
  final List<Map<String, dynamic>> arranged = [];
  final Set<String> knownModels = {};
  final List<String> deleted = [];
  final Map<String, int> _asked = {};

  /// Files sent to be read, what comes of each, and how many times it answers "running" before that.
  final List<({String kind, Uint8List bytes})> files = [];
  Map<String, Object?> fileResult = const {};
  ({String code, String message})? fileError;
  int readsFor = 0;

  /// What was asked to be joined, how many pieces that comes to, and why it cannot be.
  final List<List<String>> joins = [];
  int pieces = 1;
  ({String code, String message})? joinError;
  final Map<String, Map<String, Object?>> _joined = {};

  /// A solid for [fileResult], which the server then has.
  Map<String, Object?> solid(String name, List<double> size, {List<double> at = const [0, 0, 0], bool hidden = false}) => {
        'name': name,
        'hidden': hidden,
        'model_id': _keep(boxStl(size[0], size[1], size[2], at: at)),
        'triangles': 12,
        'size_mm': size,
        'closed': true,
      };

  static http.Response json(Object? body, [int status = 200]) => http.Response.bytes(utf8.encode(jsonEncode(body)), status);

  static http.Response refusal(String code, {String message = '', String? field, int status = 422}) =>
      json({'detail': {'code': code, 'message': message, 'field': field}}, status);

  /// Whether the app has hung up.
  bool closed = false;

  late final http.Client client = _Closing(_answers, () => closed = true);

  late final MockClient _answers = MockClient((request) async {
    final path = request.url.path.replaceFirst(RegExp('^/slicer'), '');
    calls.add('${request.method} $path');
    final key = '${request.method} ${path.replaceFirst(RegExp(r'^/(jobs|files)/[^/]+'), path.startsWith('/files') ? '/files/*' : '/jobs/*')}';
    await hold[key];
    final other = instead[key];
    if (other != null && other.isNotEmpty) return other.removeAt(0);
    if (request.headers['X-API-Key'] != 'key') return json({'detail': 'no'}, 401);
    return _answer(request, path);
  });

  http.Response _answer(http.Request request, String path) {
    final parts = path.split('/').skip(1).toList();
    switch ((request.method, parts.first)) {
      case ('GET', 'health'):
        return json({'status': 'ok', 'api_features': features});
      case ('GET', 'info'):
        return json({'available': installed, 'engine': 'OrcaSlicer', 'version': '9.9.9', 'licence': 'AGPL-3.0', 'source_url': 'https://example.test/orca/9.9.9'});
      case ('GET', 'printers') when parts.length == 1:
        return json([for (final p in printers.values) {'id': p['id'], 'maker': p['maker'], 'name': p['name'], 'nozzle_mm': p['nozzle_mm'], 'checked': checked[p['id']]}]);
      case ('GET', 'printers') when parts.last == 'code':
        return json({'start': 'G28 ; made up start of ${parts[1]}', 'end': 'M104 S0'});
      case ('POST', 'printer'):
        return _ownPrinter((jsonDecode(request.body) as Map<String, dynamic>)['printer'] as Map<String, dynamic>);
      case ('POST', 'filaments'):
        return json(filaments[((jsonDecode(request.body) as Map)['printer'] as Map)['base']]);
      case ('POST', 'defaults'):
        final asked = jsonDecode(request.body) as Map<String, dynamic>, plastic = asked['filament'];
        if (plastic is Map<String, dynamic>) own.add(plastic);
        return _defaults(plastic is Map ? plastic['base'] as String : plastic as String, asked['quality'] as String, plastic is Map ? plastic : const {});
      case ('GET', 'printers') when parts.length == 2:
        return json(printers[parts[1]]);
      case ('GET', 'printers'):
        return json(filaments[parts[1]]);
      case ('GET', 'defaults'):
        return _defaults(request.url.queryParameters['filament']!, request.url.queryParameters['quality']!);
      case ('POST', 'document'):
        return _bodies(request, parts[2]);
      case ('GET', 'models'):
        if (!knownModels.contains(parts[1])) return refusal('model_expired', message: 'Gone.', status: 404);
        return http.Response.bytes(models[int.parse(parts[1].split('-').last) - 1], 200);
      case ('POST', 'models'):
        final id = _keep(request.bodyBytes);
        return json({'model_id': id, 'triangles': 12, 'size_mm': [1, 1, 1], 'closed': true});
      case ('POST', 'files'):
        files.add((kind: request.url.queryParameters['kind']!, bytes: request.bodyBytes));
        return json({'file_id': 'file-${files.length}'});
      case ('POST', 'join'):
        final ids = ((jsonDecode(request.body) as Map)['models'] as List).cast<String>();
        for (final (i, id) in ids.indexed) {
          if (!knownModels.contains(id)) return refusal('model_expired', message: 'Gone.', field: 'models[$i]', status: 404);
        }
        joins.add(ids);
        // Only put side by side: good enough to see where each of them is.
        final all = encodeSliceStl(Float32List.fromList([for (final id in ids) ...stlCorners(models[int.parse(id.split('-').last) - 1])]));
        _joined['join-${joins.length}'] = {
          'solids': [
            {'name': '', 'hidden': false, 'model_id': _keep(all), 'triangles': (all.length - 84) ~/ 50, 'size_mm': [1, 1, 1], 'closed': true},
          ],
          'missing': <String>[],
          'left_out': 0,
          'pieces': pieces,
        };
        return json({'file_id': 'join-${joins.length}'});
      case ('GET', 'files'):
        final asked = _asked[parts[1]] = (_asked[parts[1]] ?? 0) + 1;
        if (asked <= readsFor) return json({'state': asked == 1 ? 'queued' : 'running', 'error': null, 'result': null});
        final joined = _joined[parts[1]];
        if (joined == null ? fileError : joinError case final e?) return json({'state': 'failed', 'error': {'code': e.code, 'message': e.message, 'field': null}, 'result': null});
        return json({'state': 'done', 'error': null, 'result': joined ?? fileResult});
      case ('DELETE', 'files'):
        deleted.add(parts[1]);
        return http.Response('', 204);
      case ('POST', 'orient'):
        if (!knownModels.contains((jsonDecode(request.body) as Map)['model_id'])) return refusal('model_expired', message: 'Gone.', status: 404);
        return json({'candidates': waysUp});
      case ('POST', 'arrange'):
        return _arrange(jsonDecode(request.body) as Map<String, dynamic>);
      case ('POST', 'jobs') when parts.length == 1:
        final order = jsonDecode(request.body) as Map<String, dynamic>;
        for (final item in order['items'] as List) {
          if (!knownModels.contains((item as Map)['model_id'])) return refusal('model_expired', message: 'Gone.', field: 'items[0]', status: 404);
        }
        orders.add(order);
        return json({'job_id': 'job-${orders.length}'});
      case ('POST', 'jobs') when parts.length == 3:
        hurried.add(parts[1]);
        return http.Response('', 204);
      case ('GET', 'jobs') when parts.length == 2:
        final wanted = orders[int.parse(parts[1].split('-').last) - 1];
        if (busy && wanted['background'] == true && !hurried.contains(parts[1])) return json({'state': 'queued', 'error': null, 'result': null});
        final asked = _asked[parts[1]] = (_asked[parts[1]] ?? 0) + 1;
        if (asked <= runsFor) return json({'state': asked == 1 ? 'queued' : 'running', 'error': null, 'result': null});
        if (fails?.call(wanted) case final code?) {
          return json({'state': 'failed', 'error': {'code': code, 'message': 'No.', 'field': null}, 'result': null});
        }
        final came = sliced?.call(wanted) ?? (seconds: seconds, supportsNeeded: supportsNeeded);
        return json({
          'state': 'done',
          'error': null,
          'result': {'seconds': came.seconds, 'grams': 20.0, 'filament_mm': 6000.0, 'layers': 100, 'gcode_bytes': gcode.length, 'supports_needed': came.supportsNeeded, 'check': check},
        });
      case ('GET', 'jobs'):
        return http.Response.bytes(gcode, 200);
      case ('DELETE', 'jobs'):
        deleted.add(parts[1]);
        return http.Response('', 204);
    }
    return json({'detail': 'Not Found'}, 404);
  }
}

/// What a server with all the settings offers, one of each kind and those that lean on others. The figures are made up.
const Map<String, Object> kMadeUpSettings = {
  'outer_wall_speed_mm_s': {'value': 30.0, 'low': 1, 'high': 100},
  'acceleration_mm_s2': {'value': 1000.0, 'low': 50, 'high': 3000},
  'outer_wall_acceleration_mm_s2': {'value': 500.0, 'low': 50, 'high': 3000},
  'outer_wall_line_mm': {'value': 0.42, 'low': 0.2, 'high': 0.8},
  'inner_wall_line_mm': {'value': 0.42, 'low': 0.2, 'high': 0.8},
  'top_layers': {'value': 4, 'low': 0, 'high': 50, 'at_least': 3, 'least_mm': 0.8},
  'infill_pattern': {'value': 'grid', 'choices': ['grid', 'gyroid', 'something_new']},
  'hole_size_mm': {'value': 0.0, 'low': -1, 'high': 1},
  'closed_gap_mm': {'value': 0.098, 'low': 0, 'high': 1},
  'fan_percent': {'value': 100.0, 'low': 0, 'high': 100},
  'fan_low_percent': {'value': 50.0, 'low': 0, 'high': 100},
  'start_code': {'value': 'G28', 'choices': ['G28']},
};

/// A body of the made-up design. Without a [stl] it is a surface.
class DesignBody {
  DesignBody(this.name, this.fingerprint, this.stl, {this.matrix = const [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0]});

  final String name;
  String fingerprint;
  Uint8List? stl;
  List<num> matrix;
}

extension on FakeSlicer {
  http.Response _defaults(String filament, String quality, [Map<dynamic, dynamic> own = const {}]) {
    final petg = filament.startsWith('petg');
    return FakeSlicer.json({
      'settings': {
        'layer_height_mm': quality == 'fine' ? 0.1 : 0.2,
        'speed_mm_s': 60.0,
        'walls': 3,
        'infill_percent': 15.0,
        'nozzle_c': own['nozzle_c'] ?? (petg ? 240.0 : 210.0),
        'bed_c': own['bed_c'] ?? (petg ? 75.0 : 55.0),
        'supports': 'off',
        'bed_grip': 'auto',
      },
      if (more.isNotEmpty) 'more': more,
      'wall_line_mm': 0.42,
      'filament_g_cm3': 1.24,
      if (maxFlow != null) 'max_flow_mm3_s': maxFlow,
    });
  }

  /// As `POST /slicer/printer` answers: the base with the user's numbers.
  http.Response _ownPrinter(Map<String, dynamic> printer) {
    own.add(printer);
    final base = printers[printer['base']];
    if (base == null) return FakeSlicer.refusal('unknown_printer', message: 'No such printer.', field: 'printer.base', status: 404);
    final wide = (printer['width_mm'] as num).toDouble(), deep = (printer['depth_mm'] as num).toDouble();
    return FakeSlicer.json({
      ...base,
      'id': '',
      'nozzle_mm': printer['nozzle_mm'],
      'outline': [[0, 0], [wide, 0], [wide, deep], [0, deep]],
      'height_mm': printer['height_mm'],
      'max_nozzle_c': printer['max_nozzle_c'],
      'max_bed_c': printer['max_bed_c'],
      'limits_confirmed': true,
      'max_speed_mm_s': printer['max_speed_mm_s'],
      'max_acceleration_mm_s2': printer['max_acceleration_mm_s2'],
    });
  }

  String _keep(Uint8List stl) {
    models.add(stl);
    knownModels.add('model-${models.length}');
    return 'model-${models.length}';
  }

  /// As `POST /document/parts/{id}/slicer-models` answers.
  http.Response _bodies(http.Request request, String part) {
    final session = request.headers['X-Document-Session'];
    final only = (jsonDecode(request.body) as Map)['fingerprints_only'] == true;
    final wanted = [for (final body in ((jsonDecode(request.body) as Map)['bodies'] as List).cast<Map<String, dynamic>>()) '${(body['occurrence_path'] as List).join('/')}|${body['body_id']}'];
    asked.add((session, wanted));
    if ('$session|$part' != openDesign) return FakeSlicer.json({'detail': 'No such part'}, 404);
    final out = <Map<String, dynamic>>[];
    for (final (i, key) in wanted.indexed) {
      final body = design[key];
      if (body == null) return FakeSlicer.refusal('unknown_body', message: 'This body is no longer in the design.', field: 'bodies[$i]', status: 404);
      final stl = body.stl;
      if (stl == null) return FakeSlicer.refusal('not_solid', message: '${body.name} is a surface, not a solid, so it cannot be printed.', field: 'bodies[$i]');
      final [path, id] = key.split('|');
      out.add({
        'occurrence_path': [for (final step in path.split('/')) if (step.isNotEmpty) step],
        'body_id': id,
        'name': body.name,
        'fingerprint': body.fingerprint,
        if (!only) 'model_id': _keep(stl),
        if (!only) 'triangles': (stl.length - 84) ~/ 50,
        'matrix': body.matrix,
      });
    }
    return FakeSlicer.json(out);
  }
}

/// Puts boxes on a rectangular plate at the first free spot of a coarse grid. Only as clever as the tests need.
extension on FakeSlicer {
  http.Response _arrange(Map<String, dynamic> asked) {
    arranged.add(asked);
    final outline = printers[asked['printer']]!['outline'] as List<List<double>>;
    final wide = outline[2][0], deep = outline[2][1], gap = (asked['gap_mm'] as num).toDouble();
    final items = (asked['items'] as List).cast<Map<String, dynamic>>();
    List<double> box(Map<String, dynamic> item) {
      final m = (item['matrix'] as List).cast<num>(), corners = stlCorners(models[int.parse('${item['model_id']}'.split('-').last) - 1]);
      final b = [double.infinity, double.infinity, double.negativeInfinity, double.negativeInfinity];
      for (var i = 0; i < corners.length; i += 3) {
        for (var axis = 0; axis < 2; axis++) {
          final v = m[axis * 4] * corners[i] + m[axis * 4 + 1] * corners[i + 1] + m[axis * 4 + 2] * corners[i + 2] + m[axis * 4 + 3];
          b[axis] = math.min(b[axis], v);
          b[axis + 2] = math.max(b[axis + 2], v);
        }
      }
      return b;
    }

    bool meet(List<double> a, List<double> b, double room) => a[0] < b[2] + room && b[0] < a[2] + room && a[1] < b[3] + room && b[1] < a[3] + room;
    final plates = <List<List<double>>>[[]], out = List<Map<String, dynamic>?>.filled(items.length, null), numbers = <int>[];
    for (final (i, item) in items.indexed) {
      if (!knownModels.contains(item['model_id'])) return FakeSlicer.refusal('model_expired', message: 'Gone.', field: 'items[$i]', status: 404);
      if (item['keep'] != true) continue;
      final b = box(item), other = plates[0].indexWhere((o) => meet(b, o, -0.05));
      if (other >= 0) return FakeSlicer.refusal('overlap', message: 'Part ${i + 1} overlaps part ${numbers[other] + 1}. Move them apart.', field: 'items[$i]');
      plates[0].add(b);
      numbers.add(i);
      out[i] = {'plate': 0, 'matrix': item['matrix']};
    }
    for (final (i, item) in items.indexed) {
      if (item['keep'] == true) continue;
      final b = box(item), m = [...(item['matrix'] as List).cast<num>()];
      for (var plate = 0; out[i] == null; plate++) {
        if (plate == plates.length) plates.add([]);
        for (var y = 1.0; y + b[3] - b[1] <= deep && out[i] == null; y += 1) {
          for (var x = 1.0; x + b[2] - b[0] <= wide; x += 1) {
            final at = [x, y, x + b[2] - b[0], y + b[3] - b[1]];
            if (plates[plate].any((o) => meet(at, o, gap))) continue;
            plates[plate].add(at);
            m[3] += x - b[0];
            m[7] += y - b[1];
            out[i] = {'plate': plate, 'matrix': m};
            break;
          }
        }
      }
    }
    return FakeSlicer.json({'items': out});
  }
}

/// Every corner of a binary STL.
List<double> stlCorners(Uint8List stl) {
  final data = ByteData.sublistView(stl);
  return [
    for (var t = 0; t < data.getUint32(80, Endian.little); t++)
      for (var i = 0; i < 9; i++) data.getFloat32(84 + t * 50 + 12 + i * 4, Endian.little),
  ];
}

Map<String, dynamic> _printer(String id, String name, {String maker = 'Acme', double nozzle = 0.4, required List<List<double>> outline, List<List<List<double>>> excluded = const []}) => {
      'id': id,
      'maker': maker,
      'name': name,
      'nozzle_mm': nozzle,
      'outline': outline,
      'excluded': excluded,
      'height_mm': 180.0,
      'max_nozzle_c': 250,
      'max_bed_c': 90,
      'limits_confirmed': id == 'tested',
      'qualities': [
        {'id': 'fine', 'name': '0.10 Fine', 'layer_height_mm': 0.1},
        {'id': 'normal', 'name': '0.20 Normal', 'layer_height_mm': 0.2},
      ],
      'default_quality': 'normal',
      'max_speed_mm_s': 500,
      'max_acceleration_mm_s2': 2000,
    };

Map<String, dynamic> _filament(String id, String name, String type, double low, double high) =>
    {'id': id, 'name': name, 'type': type, 'nozzle_low_c': low, 'nozzle_high_c': high};

/// A box as a binary STL: 12 triangles, one corner at [at].
Uint8List boxStl(double x, double y, double z, {List<double> at = const [0, 0, 0]}) => encodeSliceStl(boxPositions(x, y, z, at: at));

Float32List boxPositions(double x, double y, double z, {List<double> at = const [0, 0, 0]}) {
  List<double> corner(int i) => [at[0] + (i & 1) * x, at[1] + (i >> 1 & 1) * y, at[2] + (i >> 2 & 1) * z];
  const faces = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]];
  return Float32List.fromList([
    for (final f in faces)
      for (final i in [f[0], f[1], f[2], f[0], f[2], f[3]]) ...corner(i),
  ]);
}

class _Closing extends http.BaseClient {
  _Closing(this._inner, this._onClose);

  final http.Client _inner;
  final void Function() _onClose;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _inner.send(request);

  @override
  void close() => _onClose();
}

/// Points the app at the made-up server, with nothing remembered but [remembered].
Future<void> useFakeServer({Map<String, Object> remembered = const {}, bool connected = true}) async {
  SharedPreferences.setMockInitialValues({if (connected) 'server_url': 'https://slicer.test', if (connected) 'api_key': 'key', ...remembered});
  await ApiConfig.load();
}

/// The real loader without its isolate, which a widget test's clock would leave waiting.
Future<LoadedModel> loadHere({required String path, required String name, required String extension, required ModelUnit unit, required Directory folder, required int maxDrawnTriangles, ModelPose? pose}) async =>
    loadModelHere(path: path, name: name, extension: extension, unit: unit, folder: folder, maxDrawnTriangles: maxDrawnTriangles, pose: pose);

/// The same for a model kept with a saved plate.
Future<LoadedModel> reopenHere(File stl, {required String name, required ModelUnit unit, required int maxDrawnTriangles}) async =>
    reopenModelHere(stl, name: name, unit: unit, maxDrawnTriangles: maxDrawnTriangles);

SlicerController controllerFor(FakeSlicer server, Directory folder, {Duration pollEvery = Duration.zero, Duration patience = Duration.zero, Duration pause = Duration.zero, Duration bigFrom = const Duration(seconds: 10), ModelLoader loader = loadHere, PrintStore? prints, Duration designPause = Duration.zero, Duration saveAfter = Duration.zero, SlicerApi? device, bool Function()? onMains, StorageService? project}) => SlicerController(
      api: SlicerApi(httpClient: server.client),
      offlineApi: device,
      onMains: onMains ?? () => false,
      pollEvery: pollEvery,
      patience: patience,
      pause: pause,
      bigFrom: bigFrom,
      loader: loader,
      reopener: reopenHere,
      prints: prints,
      saveAfter: saveAfter,
      designPause: designPause,
      temporaryFolder: () async => folder,
      projectFiles: () => project ?? DesktopStorageService(),
    );
