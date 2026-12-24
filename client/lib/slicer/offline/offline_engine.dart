/// Runs the offline engine once: a model and the engine's own settings in, raw G-code out. Nothing here has been checked for safety yet:
/// that is `offline_slicer.dart`, and nobody else should use this.
///
/// The engine is not trusted. It sits in a page with no network and no files, and everything it says is read as if it came from a stranger.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;

import '../slice_runner.dart' show SliceStopped;
import '../slicer_api.dart' show SlicerApiException;
import 'engine_page.dart';

/// This device has no web view that can run the engine, or it did not start.
const String kNoEngine = 'no_offline_engine';

/// The most G-code taken: a phone has to hold it a few times over. The largest file seen from the server was 33 MB.
const int kMostGcodeBytes = 120 * 1000 * 1000;

const int _piece = 384 * 1024;

class EngineOutput {
  const EngineOutput({required this.lines, required this.layers, required this.seconds, required this.warnings});

  /// In pieces of many lines each, as they came.
  final List<String> lines;
  final int layers;

  /// The engine's own estimate. It knows nothing of the time a printer takes to speed up.
  final double seconds;
  final Set<String> warnings;
}

class EngineRun {
  EngineRun({this.onProgress});

  /// From 0 to 1.
  final void Function(double part)? onProgress;

  final Completer<Never> _stopped = Completer()..future.ignore();

  bool get stopped => _stopped.isCompleted;

  /// Ends it at once. Whoever waits for it gets a [SliceStopped].
  void stop() {
    if (!stopped) _stopped.completeError(const SliceStopped());
  }
}

class OfflineEngine {
  OfflineEngine({
    EnginePage Function()? page,
    Future<String> Function(String asset)? asset,
    this.timeLimit = const Duration(minutes: 15),
    this.startLimit = const Duration(seconds: 40),
  })  : _newPage = page ?? systemWebView,
        _asset = asset ?? rootBundle.loadString;

  final EnginePage Function() _newPage;
  final Future<String> Function(String asset) _asset;

  /// For the slice itself. A phone can be ten times slower than a PC.
  final Duration timeLimit;
  final Duration startLimit;

  /// [vertices]: nine numbers a triangle, in mm, the middle of the plate at 0,0. Throws a [SlicerApiException], or [SliceStopped].
  Future<EngineOutput> run(EngineRun run, {required Float32List vertices, required Map<String, Object?> settings}) async {
    final page = _newPage();
    final job = _Job(page, run);
    try {
      final done = Future.any([job.done.future, run._stopped.future]);
      done.ignore();
      final open = _open(page, job);
      open.ignore();
      await Future.any([open, done]).timeout(startLimit, onTimeout: () => throw _noEngine());
      // Handing over a large model can take a slow phone a while, so that counts as slicing.
      final sent = _send(page, job, vertices, settings).then((_) => done);
      sent.ignore();
      return await Future.any([sent, done]).timeout(timeLimit, onTimeout: () => throw SlicerApiException('timed_out', message: 'Slicing took too long on this device and was stopped. Try a simpler model or thicker layers.'));
    } on SlicerApiException {
      rethrow;
    } on SliceStopped {
      rethrow;
    } catch (e) {
      // Whatever a plugin throws when there is no web view, or it broke.
      throw _noEngine();
    } finally {
      job.over = true;
      // Not waited for: a page that hangs may never answer, and the result does not depend on it.
      unawaited(page.close().catchError((_) {}));
    }
  }

  Future<void> _open(EnginePage page, _Job job) async {
    final html = await _asset('assets/offline_engine/page.html');
    if (job.over) return;
    await page.open(html, job.take);
    await job.ready.future;
  }

  Future<void> _send(EnginePage page, _Job job, Float32List vertices, Map<String, Object?> settings) async {
    final code = utf8.encode(await _asset('assets/offline_engine/engine.js'));
    final model = vertices.buffer.asUint8List(vertices.offsetInBytes, vertices.lengthInBytes);
    for (final (name, bytes) in [('engine', code), ('model', model)]) {
      for (var at = 0; at < bytes.length; at += _piece) {
        if (job.over || job.run.stopped) return;
        await page.run("didsa.put('$name','${base64Encode(Uint8List.sublistView(bytes, at, math.min(at + _piece, bytes.length)))}')");
      }
    }
    await page.run('didsa.start(${jsonEncode(settings)})');
  }
}

SlicerApiException _noEngine() => SlicerApiException(kNoEngine, message: 'The offline slicer could not start on this device.');

class _Job {
  _Job(this.page, this.run);

  final EnginePage page;
  final EngineRun run;
  final Completer<void> ready = Completer()..future.ignore();
  final Completer<EngineOutput> done = Completer()..future.ignore();
  bool over = false;

  final List<String> _lines = [];
  int _size = 0;
  final Set<String> _warnings = {};

  void _fail(String code, [String? message]) {
    if (!done.isCompleted) done.completeError(SlicerApiException(code, message: message));
  }

  void take(String message) {
    if (over || done.isCompleted) return;
    if (message == kPageGone) return _fail('slicer_failed', 'The system ended the offline slicer, most likely because memory ran out. Close other apps, or slice a simpler model.');
    final Object? said;
    try {
      said = jsonDecode(message);
    } on FormatException {
      return _fail('slicer_failed');
    }
    switch (said) {
      case {'ready': true, 'workers': final bool workers}:
        if (!workers) return ready.isCompleted ? null : ready.completeError(_noEngine());
        if (!ready.isCompleted) ready.complete();
      case {'progress': final num part}:
        if (part.isFinite) run.onProgress?.call(part.toDouble().clamp(0, 1));
      case {'warning': final String words}:
        if (_warnings.length < 20) _warnings.add(words.substring(0, math.min(words.length, 200)));
      case {'lines': final String lines}:
        _size += lines.length;
        if (_size > kMostGcodeBytes) return _fail('too_large');
        _lines.add(lines);
        unawaited(page.run('didsa.took()').catchError((_) {}));
      case {'done': {'layers': final int layers, 'seconds': final num seconds}} when layers > 0 && seconds.isFinite && seconds > 0:
        done.complete(EngineOutput(lines: _lines, layers: layers, seconds: seconds.toDouble(), warnings: _warnings));
      default: // An error, or something it never says.
        _fail('slicer_failed');
    }
  }
}
