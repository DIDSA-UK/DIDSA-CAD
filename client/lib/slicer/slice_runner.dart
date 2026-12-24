/// One slice from start to finish: sends the models the server does not have, orders the job, and follows it to its end.
///
/// The slicer screen's own slice, each of the ways up being compared, and each stop of the time slider sliced ahead is a [SliceRun].
/// Whoever starts one can stop it at any moment, and the server is then told to drop its job.
library;

import 'dart:async';
import 'dart:math' as math;

import 'slicer_api.dart';
import 'slicer_part.dart';

/// A model with more triangles than this (20 MB) is not sent before the user asks for a slice: it may be a phone's own data they pay for.
const int kMostSentUnasked = 400000;

/// Whether [model] would have to be sent, and is too large to send without being asked.
bool waitsToBeSent(LoadedModel model) => model.modelId == null && model.mesh.sourceTriangleCount > kMostSentUnasked;

/// [ordering]: the server is looking the part over before it takes the job, which can take minutes for a large one.
enum SlicePhase { idle, sending, ordering, waiting, slicing }

/// This run was stopped: whoever stopped it has already tidied up.
class SliceStopped implements Exception {
  const SliceStopped();
}

class SliceRun {
  SliceRun({this.onPhase, bool background = false}) : _background = background;

  void Function(SlicePhase phase)? onPhase;
  SlicePhase _phase = SlicePhase.idle;

  /// Nobody is waiting for it, so the server lets everybody else's jobs go first.
  bool _background;

  /// Since the server last began to work on it. It begins again after giving way to another.
  final Stopwatch _working = Stopwatch();

  /// About how long the server worked on it: give or take the time between two questions.
  Duration get took => _working.elapsed;

  /// The server's name for the job, from when it is known.
  String? jobId;
  bool _stopped = false;
  _Upload? _upload;

  bool get stopped => _stopped;

  void _check() {
    if (_stopped) throw const SliceStopped();
  }

  void _enter(SlicePhase phase) {
    if (phase == _phase) return;
    _phase = phase;
    _working
      ..stop()
      ..reset();
    if (phase == SlicePhase.slicing) _working.start();
    onPhase?.call(phase);
  }

  /// Somebody is waiting for it from now on, and is told how far it is.
  void hurry(void Function(SlicePhase phase) onPhase) {
    _background = false;
    this.onPhase = onPhase;
    if (_phase != SlicePhase.idle) onPhase(_phase);
  }
}

/// A model on its way to the server, for every run that needs it.
class _Upload {
  final Completer<void> abort = Completer<void>();
  final Set<SliceRun> users = {};
  late final Future<void> done;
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
    required Object printer,
    required Object filament,
    required String quality,
    required Map<String, Object> settings,
    required List<({PlatePart part, List<double> rows})> items,
  }) =>
      _track(() async {
        // As they are now: a part can be given a newer model while this waits.
        final models = [for (final item in items) item.part.model];
        final job = await withModels(run, {...models}, () async {
          run._enter(SlicePhase.ordering);
          final bool background;
          final id = await api.addJob(SliceOrder(
            printer: printer,
            filament: filament,
            quality: quality,
            settings: settings,
            items: [for (final (i, item) in items.indexed) SliceItem(modelId: models[i].modelId!, matrix: item.rows)],
            background: background = run._background,
          ));
          if (run._stopped) {
            forget(id);
            throw const SliceStopped();
          }
          run.jobId = id;
          return _follow(run, id, background: background);
        });
        return job.result ?? (throw job.error ?? SlicerApiException(job.state == SliceJobState.cancelled ? 'unknown_job' : 'slicer_failed'));
      }());

  /// Does [work] once the server has all the [models]. It keeps a model for an hour: if one has gone, they are sent again without
  /// bothering the user, once.
  Future<T> withModels<T>(SliceRun run, Set<LoadedModel> models, Future<T> Function() work) async {
    for (var again = false;; again = true) {
      var used = const <String?>[];
      try {
        await _send(run, models);
        used = [for (final model in models) model.modelId];
        final done = await work();
        run._check();
        return done;
      } on SlicerApiException catch (e) {
        run._check();
        if (e.code != 'model_expired' || again) rethrow;
        for (final (i, model) in models.indexed) {
          // Another run may have sent it again already.
          if (model.modelId == used.elementAtOrNull(i)) model.modelId = null;
        }
      }
    }
  }

  Future<void> _send(SliceRun run, Set<LoadedModel> models) async {
    run._enter(SlicePhase.sending);
    for (final model in models) {
      if (model.modelId != null) continue;
      // The server had it, and has cleared it away.
      if (run._background && waitsToBeSent(model)) throw SlicerApiException('model_expired');
      final upload = run._upload = _uploads[model] ??= _begin(model);
      upload.users.add(run);
      try {
        await upload.done;
      } finally {
        run._upload = null;
      }
      run._check();
    }
  }

  final Map<LoadedModel, _Upload> _uploads = {};

  /// Something else slices from now on: a model on its way here gets no name that the other would not know.
  bool _retired = false;
  void retire() {
    _retired = true;
    dropUploads();
  }

  _Upload _begin(LoadedModel model) {
    final upload = _Upload();
    upload.done = api.addModel(model.stl, abort: upload.abort.future).then((sent) {
      if (!_retired) model.modelId = sent.id;
    }).whenComplete(() {
      if (identical(_uploads[model], upload)) _uploads.remove(model);
    });
    return upload;
  }

  Future<SliceJob> _follow(SliceRun run, String id, {required bool background}) async {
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
        if (background && !run._background) {
          await api.hurryJob(id);
          run._check();
          background = false;
        }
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

  /// Stops a run, here and on the server. With [keepUpload] a model on its way goes on, for the next run that needs it.
  void stop(SliceRun run, {bool keepUpload = false}) {
    if (run._stopped) return;
    run._stopped = true;
    if (run._upload case final upload?) {
      upload.users.remove(run);
      if (!keepUpload) dropUploads();
    }
    forget(run.jobId);
    run.jobId = null;
  }

  /// Aborts whatever is being sent that no run waits for any more. Whoever needs it next sends it anew.
  void dropUploads() => _uploads.removeWhere((_, upload) {
        if (upload.users.isNotEmpty) return false;
        if (!upload.abort.isCompleted) upload.abort.complete();
        return true;
      });

  void forget(String? jobId) {
    if (jobId != null) _forgetting = Future.wait([_forgetting, api.deleteJob(jobId).then((_) {}, onError: (_) {})]);
  }

  /// When every run has ended and the server has been told what to drop: only then may the connection be closed.
  Future<void> settled() async {
    await _running;
    await _forgetting;
  }
}
