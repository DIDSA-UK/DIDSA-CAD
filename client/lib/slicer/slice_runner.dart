/// One slice from start to finish: sends the models the server does not have, orders the job, and follows it to its end.
///
/// The slicer screen's own slice, and each of the ways up being compared, is a [SliceRun]. Whoever starts one can stop it at any moment,
/// and the server is then told to drop its job.
library;

import 'dart:async';
import 'dart:math' as math;

import 'slicer_api.dart';
import 'slicer_part.dart';

/// [ordering]: the server is looking the part over before it takes the job, which can take minutes for a large one.
enum SlicePhase { idle, sending, ordering, waiting, slicing }

/// This run was stopped: whoever stopped it has already tidied up.
class SliceStopped implements Exception {
  const SliceStopped();
}

class SliceRun {
  SliceRun({this.onPhase});

  final void Function(SlicePhase phase)? onPhase;
  SlicePhase _phase = SlicePhase.idle;

  /// The server's name for the job, from when it is known.
  String? jobId;
  bool _stopped = false;
  Completer<void>? _sending;

  bool get stopped => _stopped;

  void _check() {
    if (_stopped) throw const SliceStopped();
  }

  void _enter(SlicePhase phase) {
    if (phase == _phase) return;
    _phase = phase;
    onPhase?.call(phase);
  }
}

class SliceRunner {
  SliceRunner(this.api, {required this.pollEvery, required this.patience});

  final SlicerApi api;
  final Duration pollEvery;

  /// How long the server may fail to answer while a slice runs before we give up: a phone changes networks, or is put away for a while.
  final Duration patience;

  /// And how many times at least: time also passes while the system has the app asleep, asking nothing.
  static const int _patientTries = 8;

  /// Every run still on its way, stopped ones too: one whose order is being answered has a job to drop on the server.
  Future<void> _running = Future.value();

  /// The jobs the server is being told to drop.
  Future<void> _forgetting = Future.value();

  Future<T> _track<T>(Future<T> work) {
    _running = Future.wait([_running, work.then((_) {}, onError: (_) {})]);
    return work;
  }

  /// The result. Throws a [SlicerApiException] when there is none, and [SliceStopped] when [run] was stopped.
  Future<SliceResult> slice(
    SliceRun run, {
    required String printer,
    required String filament,
    required String quality,
    required Map<String, Object> settings,
    required List<({PlatePart part, List<double> rows})> items,
  }) =>
      _track(() async {
        final job = await withModels(run, [for (final item in items) item.part], () async {
          run._enter(SlicePhase.ordering);
          final id = await api.addJob(SliceOrder(
            printer: printer,
            filament: filament,
            quality: quality,
            settings: settings,
            items: [for (final item in items) SliceItem(modelId: item.part.modelId!, matrix: item.rows)],
          ));
          if (run._stopped) {
            forget(id);
            throw const SliceStopped();
          }
          run.jobId = id;
          return _follow(run, id);
        });
        return job.result ?? (throw job.error ?? SlicerApiException(job.state == SliceJobState.cancelled ? 'unknown_job' : 'slicer_failed'));
      }());

  /// Does [work] once the server has the models of [parts]. It keeps a model for an hour: if one has gone, they are sent again without
  /// bothering the user, once.
  Future<T> withModels<T>(SliceRun run, List<PlatePart> parts, Future<T> Function() work) async {
    for (var again = false;; again = true) {
      try {
        await _send(run, parts);
        final done = await work();
        run._check();
        return done;
      } on SlicerApiException catch (e) {
        run._check();
        if (e.code != 'model_expired' || again) rethrow;
        for (final part in parts) {
          part.modelId = null;
        }
      }
    }
  }

  Future<void> _send(SliceRun run, List<PlatePart> parts) async {
    run._enter(SlicePhase.sending);
    for (final part in parts) {
      if (part.modelId != null) continue;
      final stop = run._sending = Completer<void>();
      final sent = await api.addModel(part.model.stl, abort: stop.future);
      part.modelId = sent.id;
      run._check();
    }
  }

  Future<SliceJob> _follow(SliceRun run, String id) async {
    var silent = 0;
    final silence = Stopwatch();
    while (true) {
      try {
        final job = await api.job(id);
        run._check();
        silent = 0;
        silence
          ..stop()
          ..reset();
        if (job.error case final error? when error.code == 'model_expired') throw error;
        if (job.state != SliceJobState.queued && job.state != SliceJobState.running) return job;
        run._enter(job.state == SliceJobState.queued ? SlicePhase.waiting : SlicePhase.slicing);
      } on SlicerApiException catch (e) {
        run._check();
        if (e.code != kNoAnswer) rethrow;
        silence.start();
        if (++silent >= _patientTries && silence.elapsed >= patience) rethrow;
      }
      // With no network every try fails at once: ask less and less often.
      await Future<void>.delayed(pollEvery * math.min(silent + 1, 7));
      run._check();
    }
  }

  /// Stops a run, here and on the server.
  void stop(SliceRun run) {
    if (run._stopped) return;
    run._stopped = true;
    if (run._sending case final sending? when !sending.isCompleted) sending.complete();
    forget(run.jobId);
    run.jobId = null;
  }

  void forget(String? jobId) {
    if (jobId != null) _forgetting = Future.wait([_forgetting, api.deleteJob(jobId).then((_) {}, onError: (_) {})]);
  }

  /// When every run has ended and the server has been told what to drop: only then may the connection be closed.
  Future<void> settled() async {
    await _running;
    await _forgetting;
  }
}
