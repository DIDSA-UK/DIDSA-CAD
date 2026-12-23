/// The server's `/slicer` API: its own small client, not tied to a document or a session.
///
/// The API is agreed in `docs/slicer-worker-briefs.md`. Lengths are millimetres. Every failure is a [SlicerApiException] whose
/// [SlicerApiException.message] can be shown as it is.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../config.dart';

/// In `/health`: the server turns bodies into models, arranges parts and finds ways up.
const String kSendFeature = 'slicer.send';

/// In `/health`: the server takes jobs that give way to everybody else's. An older one does not refuse them: it would run them as any other.
const String kBackgroundFeature = 'slicer.background';

/// Codes of our own, for what goes wrong before the slicer gets to answer.
const String kNoServer = 'no_server';
const String kNoAnswer = 'no_answer';
const String kKeyRefused = 'key_refused';
const String kNoSlicer = 'no_slicer';
const String kBadAnswer = 'bad_answer';
const String kShortFile = 'short_file';

/// What to say for a code that came without a message. The server's own message is better when there is one: it has the numbers.
const Map<String, String> kSlicerErrorWords = {
  kNoServer: 'Slicing is done by a DIDSA server, and this device is not connected to one yet.',
  kNoAnswer: "The server isn't answering. Check your connection and try again.",
  kKeyRefused: 'The server refused the key. Check it under Server on the home screen.',
  kNoSlicer: 'This server has no slicer. Update it, or connect to another one.',
  kBadAnswer: "The server gave an answer this app can't read. Try again, or update the app.",
  kShortFile: 'The file did not arrive complete, so it was not kept. Try again.',
  'not_installed': 'This server was set up without the slicer.',
  'queue_full': 'The server is busy with other slices. Try again in a few minutes.',
  'unknown_printer': "The server doesn't know this printer. Choose another.",
  'unknown_filament': "This printer can't use that filament. Choose another.",
  'unknown_quality': "This printer doesn't have that layer setting. Choose another.",
  'unknown_setting': "The server doesn't know one of these settings. Update the server.",
  'unknown_job': 'The server no longer has this slice. Slice it again.',
  'unknown_body': 'That part is no longer in the design. Send it again.',
  'out_of_range': 'One of the settings is outside what can be printed.',
  'over_temperature': 'That is hotter than this printer can safely go.',
  'off_plate': "The part doesn't fit on the plate.",
  'too_tall': 'The part is taller than this printer can print.',
  'overlap': 'Two parts are in the same place. Move them apart.',
  'mesh_open': 'The part has holes in its surface, so it cannot be sliced. Repair the model first.',
  'bad_model': "The server can't use this model. The file may be damaged.",
  'not_solid': 'That is a surface, not a solid, so it cannot be printed.',
  'too_large': 'This model is too big or too detailed for the server.',
  'model_expired': 'The server no longer has this model. Slice it again to send it again.',
  'slicer_failed': 'The slicer could not slice this part.',
  'empty_layer': 'Part of this has nothing in it to print. The model may be faulty there, too thin, or need supports.',
  'unsafe_gcode': 'The finished file failed our safety check, so it is not offered.',
  'timed_out': 'Slicing took too long and was stopped. Try a simpler model or thicker layers.',
  'bad_request': "The server didn't understand the request. Update the app or the server.",
  'not_ready': 'The file is not ready yet.',
};

class SlicerApiException implements Exception {
  SlicerApiException(this.code, {String? message, this.field})
      : message = message != null && message.trim().isNotEmpty ? message.trim() : kSlicerErrorWords[code] ?? 'Something went wrong while slicing ($code).';

  final String code;
  final String message;

  /// Which setting or part it is about, as the API names it (`nozzle_c`, `items[0]`).
  final String? field;

  @override
  String toString() => message;
}

class SlicerInfo {
  const SlicerInfo({required this.available, required this.engine, this.version, required this.licence, required this.sourceUrl});

  factory SlicerInfo.fromJson(Map<String, dynamic> json) => SlicerInfo(
        available: json['available'] == true,
        engine: json['engine'] as String? ?? 'OrcaSlicer',
        version: json['version'] as String?,
        licence: json['licence'] as String? ?? '',
        sourceUrl: json['source_url'] as String? ?? '',
      );

  final bool available;
  final String engine;
  final String? version;
  final String licence;
  final String sourceUrl;
}

/// One line of the printer list.
class PrinterSummary {
  const PrinterSummary({required this.id, required this.maker, required this.name, required this.nozzleMm, required this.checked});

  factory PrinterSummary.fromJson(Map<String, dynamic> json) => PrinterSummary(
        id: json['id'] as String,
        maker: json['maker'] as String,
        name: json['name'] as String,
        nozzleMm: (json['nozzle_mm'] as num).toDouble(),
        checked: json['checked'] == true,
      );

  final String id;
  final String maker;
  final String name;
  final double nozzleMm;

  /// False: the printer's own start code hides steps nobody can check from the file.
  final bool checked;
}

class PrintQuality {
  const PrintQuality({required this.id, required this.name, required this.layerHeightMm});

  factory PrintQuality.fromJson(Map<String, dynamic> json) => PrintQuality(
        id: json['id'] as String,
        name: json['name'] as String,
        layerHeightMm: (json['layer_height_mm'] as num).toDouble(),
      );

  final String id;
  final String name;
  final double layerHeightMm;
}

typedef PlatePoint = ({double x, double y});

List<PlatePoint> _points(Object? json) => [
      for (final p in json as List) (x: ((p as List)[0] as num).toDouble(), y: (p[1] as num).toDouble()),
    ];

/// A printer's plate and limits. [outline] and [excluded] are in plate millimetres, seen from above, the front towards smaller y.
class PrinterDetails {
  const PrinterDetails({
    required this.id,
    required this.maker,
    required this.name,
    required this.nozzleMm,
    required this.outline,
    required this.excluded,
    required this.heightMm,
    required this.maxNozzleC,
    required this.maxBedC,
    required this.limitsConfirmed,
    required this.qualities,
    required this.defaultQuality,
  });

  factory PrinterDetails.fromJson(Map<String, dynamic> json) => PrinterDetails(
        id: json['id'] as String,
        maker: json['maker'] as String,
        name: json['name'] as String,
        nozzleMm: (json['nozzle_mm'] as num).toDouble(),
        outline: _points(json['outline']),
        excluded: [for (final area in json['excluded'] as List? ?? const []) _points(area)],
        heightMm: (json['height_mm'] as num).toDouble(),
        maxNozzleC: (json['max_nozzle_c'] as num).toDouble(),
        maxBedC: (json['max_bed_c'] as num).toDouble(),
        limitsConfirmed: json['limits_confirmed'] == true,
        qualities: [for (final q in json['qualities'] as List) PrintQuality.fromJson(q as Map<String, dynamic>)],
        defaultQuality: json['default_quality'] as String,
      );

  final String id;
  final String maker;
  final String name;
  final double nozzleMm;
  final List<PlatePoint> outline;
  final List<List<PlatePoint>> excluded;
  final double heightMm;
  final double maxNozzleC;
  final double maxBedC;
  final bool limitsConfirmed;
  final List<PrintQuality> qualities;
  final String defaultQuality;
}

class Filament {
  const Filament({required this.id, required this.name, required this.type, this.nozzleLowC, this.nozzleHighC});

  factory Filament.fromJson(Map<String, dynamic> json) => Filament(
        id: json['id'] as String,
        name: json['name'] as String,
        type: json['type'] as String? ?? '',
        nozzleLowC: (json['nozzle_low_c'] as num?)?.toDouble(),
        nozzleHighC: (json['nozzle_high_c'] as num?)?.toDouble(),
      );

  final String id;
  final String name;
  final String type;
  final double? nozzleLowC;
  final double? nozzleHighC;
}

/// The names of the settings, in the API and in what this app saves.
abstract final class SettingName {
  static const layerHeight = 'layer_height_mm';
  static const speed = 'speed_mm_s';
  static const walls = 'walls';
  static const infill = 'infill_percent';
  static const nozzle = 'nozzle_c';
  static const bed = 'bed_c';
  static const supports = 'supports';
  static const bedGrip = 'bed_grip';

  static const all = [nozzle, bed, speed, layerHeight, walls, infill, supports, bedGrip];
}

/// What a printer, a filament and a quality come to before the user changes anything. A setting is a number or a word.
class SlicerDefaults {
  const SlicerDefaults({required this.settings, required this.wallLineMm, required this.filamentGCm3, this.maxFlowMm3S, this.maxSpeedMmS});

  factory SlicerDefaults.fromJson(Map<String, dynamic> json) => SlicerDefaults(
        settings: {for (final e in (json['settings'] as Map<String, dynamic>).entries) if (e.value is num || e.value is String) e.key: e.value as Object},
        wallLineMm: (json['wall_line_mm'] as num).toDouble(),
        filamentGCm3: (json['filament_g_cm3'] as num).toDouble(),
        maxFlowMm3S: (json['max_flow_mm3_s'] as num?)?.toDouble(),
        maxSpeedMmS: (json['max_speed_mm_s'] as num?)?.toDouble(),
      );

  final Map<String, Object> settings;
  final double wallLineMm;
  final double filamentGCm3;

  /// The most plastic the filament's profile lets through in a second. Null from an older server.
  final double? maxFlowMm3S;

  /// The fastest speed the server accepts for this printer. Null from an older server.
  final double? maxSpeedMmS;
}

class UploadedModel {
  const UploadedModel({required this.id, required this.triangles, required this.closed});

  factory UploadedModel.fromJson(Map<String, dynamic> json) =>
      UploadedModel(id: json['model_id'] as String, triangles: (json['triangles'] as num).toInt(), closed: json['closed'] == true);

  final String id;
  final int triangles;
  final bool closed;
}

/// One part of an order: a model and where it stands, 12 numbers, the first three rows of a 4x4 matrix, row by row.
class SliceItem {
  const SliceItem({required this.modelId, required this.matrix});

  final String modelId;
  final List<double> matrix;

  Map<String, dynamic> toJson() => {'model_id': modelId, 'matrix': matrix};
}

class SliceOrder {
  const SliceOrder({required this.printer, required this.filament, required this.quality, required this.settings, required this.items, this.background = false});

  final String printer;
  final String filament;
  final String quality;
  final Map<String, Object> settings;
  final List<SliceItem> items;

  /// Nobody is waiting for it. Only for a server with [kBackgroundFeature].
  final bool background;

  Map<String, dynamic> toJson() => {
        'printer': printer,
        'filament': filament,
        'quality': quality,
        'settings': settings,
        'items': [for (final item in items) item.toJson()],
        if (background) 'background': true,
      };
}

List<double> _matrix(Object? json) {
  final matrix = [for (final n in json as List) (n as num).toDouble()];
  if (matrix.length != 12 || matrix.any((n) => !n.isFinite)) throw const FormatException('not a matrix');
  return matrix;
}

/// A way up worth trying: where the server would stand the part, as in [SliceItem.matrix], and a few words about it.
class WayUpAnswer {
  const WayUpAnswer({required this.matrix, required this.note});

  factory WayUpAnswer.fromJson(Map<String, dynamic> json) {
    return WayUpAnswer(matrix: _matrix(json['matrix']), note: json['note'] as String? ?? '');
  }

  final List<double> matrix;
  final String note;
}

class SliceResult {
  const SliceResult({
    required this.seconds,
    required this.grams,
    required this.filamentMm,
    required this.layers,
    required this.gcodeBytes,
    required this.supportsNeeded,
    required this.fullyChecked,
  });

  factory SliceResult.fromJson(Map<String, dynamic> json) => SliceResult(
        seconds: (json['seconds'] as num).toDouble(),
        grams: (json['grams'] as num).toDouble(),
        filamentMm: (json['filament_mm'] as num).toDouble(),
        layers: (json['layers'] as num).toInt(),
        gcodeBytes: (json['gcode_bytes'] as num).toInt(),
        supportsNeeded: json['supports_needed'] == true,
        fullyChecked: json['check'] == 'passed',
      );

  final double seconds;
  final double grams;
  final double filamentMm;
  final int layers;
  final int gcodeBytes;
  final bool supportsNeeded;

  /// False: some of the printer's steps are its own macros, so only part of the file could be checked.
  final bool fullyChecked;
}

enum SliceJobState { queued, running, done, failed, cancelled }

class SliceJob {
  const SliceJob({required this.state, this.error, this.result});

  factory SliceJob.fromJson(Map<String, dynamic> json) {
    final error = json['error'];
    final result = json['result'];
    return SliceJob(
      state: SliceJobState.values.byName(json['state'] as String),
      error: error is Map<String, dynamic>
          ? SlicerApiException(error['code'] as String? ?? 'slicer_failed', message: error['message'] as String?, field: error['field'] as String?)
          : null,
      result: result is Map<String, dynamic> ? SliceResult.fromJson(result) : null,
    );
  }

  final SliceJobState state;
  final SlicerApiException? error;
  final SliceResult? result;
}

/// Talks to the server in `ApiConfig`. [httpClient] is for tests.
class SlicerApi {
  SlicerApi({http.Client? httpClient, this.timeout = const Duration(seconds: 20), this.orderTimeout = const Duration(minutes: 5), this.fileTimeout = const Duration(minutes: 15)})
      : _http = httpClient ?? http.Client();

  final http.Client _http;
  final Duration timeout;

  /// For ordering a job: an older server looks at every triangle before it answers, and it may be a Raspberry Pi. Giving up early would
  /// leave it with a job nobody knows of.
  final Duration orderTimeout;

  /// For sending a model or fetching a finished file: either can be 100 MB or more over a phone's connection.
  final Duration fileTimeout;

  Uri _uri(String path, [Map<String, String>? query]) => Uri.parse('${ApiConfig.baseUrl}/slicer$path').replace(queryParameters: query);

  Map<String, String> get _headers => {'X-API-Key': ApiConfig.apiKey};

  Future<SlicerInfo> info() async => _read(await _send('GET', _uri('/info')), (json) => SlicerInfo.fromJson(json as Map<String, dynamic>));

  Future<List<PrinterSummary>> printers() async => _read(
        await _send('GET', _uri('/printers')),
        (json) => [for (final p in json as List) PrinterSummary.fromJson(p as Map<String, dynamic>)],
      );

  Future<PrinterDetails> printer(String id) async =>
      _read(await _send('GET', _uri('/printers/$id')), (json) => PrinterDetails.fromJson(json as Map<String, dynamic>));

  Future<List<Filament>> filaments(String printerId) async => _read(
        await _send('GET', _uri('/printers/$printerId/filaments')),
        (json) => [for (final f in json as List) Filament.fromJson(f as Map<String, dynamic>)],
      );

  Future<SlicerDefaults> defaults({required String printer, required String filament, required String quality}) async => _read(
        await _send('GET', _uri('/defaults', {'printer': printer, 'filament': filament, 'quality': quality})),
        (json) => SlicerDefaults.fromJson(json as Map<String, dynamic>),
      );

  /// Sends an STL file, piece by piece from the disk. Completing [abort] stops it.
  Future<UploadedModel> addModel(File stl, {Future<void>? abort}) async {
    final response = await _answer(() async {
      final request = http.AbortableStreamedRequest('POST', _uri('/models'), abortTrigger: abort)
        ..headers.addAll({..._headers, 'Content-Type': 'model/stl'})
        ..contentLength = await stl.length();
      unawaited(stl.openRead().cast<List<int>>().pipe(request.sink).catchError((Object _) {}));
      return http.Response.fromStream(await _http.send(request));
    }, fileTimeout);
    return _read(response, (json) => UploadedModel.fromJson(json as Map<String, dynamic>));
  }

  /// What the server says it can do, in `/health`. An older one says nothing.
  Future<Set<String>> features() async => _read(
        await _send('GET', Uri.parse('${ApiConfig.baseUrl}/health')),
        (json) => ((json as Map<String, dynamic>)['api_features'] as List? ?? const []).whereType<String>().toSet(),
      );

  /// Ways up worth trying, the best guess first, each in the middle of the plate. The server may take a minute over a large part.
  Future<List<WayUpAnswer>> orient({required String printer, required String modelId}) async => _read(
        await _send('POST', _uri('/orient'), body: jsonEncode({'printer': printer, 'model_id': modelId}), within: orderTimeout),
        (json) => [for (final way in (json as Map<String, dynamic>)['candidates'] as List) WayUpAnswer.fromJson(way as Map<String, dynamic>)],
      );

  /// Room for all the parts, on as many plates as they need, counted from 0, in the order asked. Kept ones stay where they are, on the first.
  Future<List<({int plate, List<double> matrix})>> arrange({required String printer, required double gapMm, required List<({SliceItem item, bool keep})> items}) async => _read(
        await _send(
          'POST',
          _uri('/arrange'),
          body: jsonEncode({
            'printer': printer,
            'gap_mm': gapMm,
            'items': [for (final i in items) {...i.item.toJson(), 'keep': i.keep}],
          }),
          within: orderTimeout,
        ),
        (json) => [
          for (final item in (json as Map<String, dynamic>)['items'] as List)
            (plate: ((item as Map<String, dynamic>)['plate'] as num).toInt(), matrix: _matrix(item['matrix'])),
        ],
      );

  Future<String> addJob(SliceOrder order) async => _read(
        await _send('POST', _uri('/jobs'), body: jsonEncode(order.toJson()), within: orderTimeout),
        (json) => (json as Map<String, dynamic>)['job_id'] as String,
      );

  Future<SliceJob> job(String id) async => _read(await _send('GET', _uri('/jobs/$id')), (json) => SliceJob.fromJson(json as Map<String, dynamic>));

  /// Somebody is waiting for this background job now.
  Future<void> hurryJob(String id) async => _check(await _send('POST', _uri('/jobs/$id/hurry')));

  Future<void> deleteJob(String id) async => _check(await _send('DELETE', _uri('/jobs/$id')));

  /// Writes the finished file to [into]. A file of another size than [expectedBytes] is thrown away: half a print file must never be saved.
  Future<void> fetchGcode(String jobId, File into, {required int expectedBytes}) async {
    try {
      await _answer(() async {
        final response = await _http.send(http.Request('GET', _uri('/jobs/$jobId/gcode'))..headers.addAll(_headers));
        if (response.statusCode != 200) _check(await http.Response.fromStream(response));
        await response.stream.pipe(into.openWrite());
      }, fileTimeout);
      if (await into.length() != expectedBytes) throw SlicerApiException(kShortFile);
    } catch (_) {
      if (await into.exists()) await into.delete();
      rethrow;
    }
  }

  Future<http.Response> _send(String method, Uri uri, {String? body, Duration? within}) => _answer(() async {
        final request = http.Request(method, uri)..headers.addAll(_headers);
        if (body != null) {
          request.headers['Content-Type'] = 'application/json';
          request.body = body;
        }
        return http.Response.fromStream(await _http.send(request));
      }, within ?? timeout);

  /// Runs [ask]; no connection, a dropped one and no answer in time all become [kNoAnswer].
  Future<T> _answer<T>(Future<T> Function() ask, Duration within) async {
    try {
      return await ask().timeout(within);
    } on SlicerApiException {
      rethrow;
    } on FileSystemException catch (e) {
      throw SlicerApiException('disk', message: "This device couldn't read or write the file: ${e.osError?.message ?? e.message}.");
    } catch (_) {
      throw SlicerApiException(kNoAnswer);
    }
  }

  void _check(http.Response response) {
    final status = response.statusCode;
    if (status >= 200 && status < 300) return;
    final Object? detail;
    try {
      final json = jsonDecode(utf8.decode(response.bodyBytes));
      detail = json is Map ? json['detail'] : null;
    } catch (_) {
      throw _withoutDetail(status);
    }
    if (detail is Map && detail['code'] is String) {
      throw SlicerApiException(detail['code'] as String, message: detail['message'] as String?, field: detail['field'] as String?);
    }
    throw _withoutDetail(status);
  }

  /// An answer that is not the slicer's: the key check, an older server, or something between the app and the server.
  SlicerApiException _withoutDetail(int status) => switch (status) {
        401 || 403 => SlicerApiException(kKeyRefused),
        404 || 405 => SlicerApiException(kNoSlicer),
        413 => SlicerApiException('too_large', message: 'This model is bigger than the connection to the server allows.'),
        >= 500 => SlicerApiException(kNoAnswer, message: "The server isn't working properly just now (error $status). Try again."),
        _ => SlicerApiException(kBadAnswer),
      };

  T _read<T>(http.Response response, T Function(Object? json) parse) {
    _check(response);
    try {
      return parse(jsonDecode(utf8.decode(response.bodyBytes)));
    } on SlicerApiException {
      rethrow;
    } catch (_) {
      throw SlicerApiException(kBadAnswer);
    }
  }

  void close() => _http.close();
}
