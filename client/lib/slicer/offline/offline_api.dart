/// The offline slicer behind the same doors as the server's: whoever slices with a [SlicerApi] can slice with this, and does not see the
/// difference. Nothing here uses the network.
library;

import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../design_link.dart';
import '../my_profiles.dart';
import '../slice_runner.dart' show SliceStopped;
import '../slicer_api.dart';
import '../slicer_files.dart' show kSlicerFolder, slicerFoldersInUse;
import 'offline_profiles.dart';
import 'offline_slicer.dart';

/// What only a server can do was asked of the app.
const String kNeedsServer = 'needs_server';

class _Job {
  _Job(this.order, this.parts) : background = order.background;

  final SliceOrder order;
  final List<OfflinePart> parts;
  bool background;
  EngineRun run = EngineRun();

  /// Stopped only for one that somebody waits for: it starts afresh after that, as on the server.
  bool givesWay = false;
  SliceJobState state = SliceJobState.queued;
  SliceResult? result;
  SlicerApiException? error;
  File? file;
}

class OfflineSlicerApi implements SlicerApi {
  OfflineSlicerApi({OfflineSlicer? slicer, Future<Directory> Function()? temporaryFolder})
      : _slicer = slicer ?? OfflineSlicer(),
        _temporaryFolder = temporaryFolder ?? getTemporaryDirectory;

  final OfflineSlicer _slicer;
  final Future<Directory> Function() _temporaryFolder;
  Future<Directory>? _folder;

  final Map<String, File> _models = {};
  final Map<String, _Job> _jobs = {};
  int _count = 0;
  bool _working = false;
  bool _closed = false;

  /// The run under way, if any: the engine takes one at a time.
  Future<void> _run = Future.value();

  @override
  Duration get timeout => Duration.zero;
  @override
  Duration get orderTimeout => Duration.zero;
  @override
  Duration get fileTimeout => Duration.zero;

  static Never _needsServer() => throw SlicerApiException(kNeedsServer, message: 'This needs a DIDSA server.');

  // ---------------------------------------------------------------------------------------------- what there is

  @override
  Future<SlicerInfo> info() async => kOfflineSlicer;

  /// Not in it: parts of a design, ways up and arranging. The app arranges by itself.
  @override
  Future<Set<String>> features() async => const {kBackgroundFeature, kOwnProfilesFeature};

  @override
  Future<List<PrinterSummary>> printers() async => kOfflinePrinters;

  static PrinterDetails _printer(String id) =>
      offlinePrinter(id) ?? (throw SlicerApiException('unknown_printer', message: 'Only the server knows this printer. Connect to it, or choose a printer of the offline slicer.', field: 'printer'));

  @override
  Future<PrinterDetails> printer(String id) async => _printer(id);

  @override
  Future<PrinterDetails> ownPrinter(MyPrinter own) async => offlineOwnPrinter(own);

  @override
  Future<({String start, String end})> printerCode(String id) async {
    _printer(id);
    return (
      start: 'The app writes this itself for each print. It homes the printer, measures the plate, heats the plate and the nozzle, and lays one line at the edge of the plate if there is room.',
      end: 'The app writes this too. It switches the heaters and the fan off, and moves the nozzle away from the print.',
    );
  }

  /// [sent] is a [PrinterDetails.sent]: an id, or all of a printer of the user's own but its name.
  static PrinterDetails _printerOf(Object sent) => sent is String
      ? _printer(sent)
      : offlineOwnPrinter(_own(() => MyPrinter.fromJson({...sent as Map<String, dynamic>, ..._noName}), 'printer'));

  static Filament _filamentOf(Object sent, PrinterDetails printer) {
    final all = offlineFilaments(printer);
    Filament base(String id) => all.where((f) => f.id == id).firstOrNull ?? (throw SlicerApiException('unknown_filament', field: 'filament'));
    if (sent is String) return base(sent);
    final own = _own(() => MyFilament.fromJson({...sent as Map<String, dynamic>, ..._noName}), 'filament');
    return Filament.ofOwn(own, base(own.base));
  }

  static const Map<String, dynamic> _noName = {'id': 'my-0', 'name': 'Yours', 'base_name': ''};

  static T _own<T>(T Function() read, String field) {
    try {
      return read();
    } on FormatException catch (e) {
      throw SlicerApiException('unknown_$field', message: e.message, field: field);
    }
  }

  @override
  Future<List<Filament>> filaments(Object printer) async => offlineFilaments(_printerOf(printer));

  @override
  Future<SlicerDefaults> defaults({required Object printer, required Object filament, required String quality}) async {
    final on = _printerOf(printer);
    return offlineDefaults(on, _filamentOf(filament, on), quality);
  }

  // ---------------------------------------------------------------------------------------------- slicing

  /// The file is read when it is sliced, from where it is.
  @override
  Future<UploadedModel> addModel(File stl, {Future<void>? abort}) async {
    final int bytes;
    try {
      bytes = await stl.length();
    } on FileSystemException {
      throw SlicerApiException('bad_model', message: 'The model could not be read from this device.');
    }
    final id = 'offline-model-${++_count}';
    _models[id] = stl;
    return UploadedModel(id: id, triangles: (bytes - 84) ~/ 50, closed: true); // whether it is closed is found out when it is sliced
  }

  @override
  Future<String> addJob(SliceOrder order) async {
    final parts = [
      for (final (i, item) in order.items.indexed)
        (stl: _models[item.modelId] ?? (throw SlicerApiException('model_expired', field: 'items[$i]')), matrix: item.matrix),
    ];
    // What is wrong with these is said at once.
    _filamentOf(order.filament, _printerOf(order.printer));
    final id = 'offline-job-${++_count}';
    _jobs[id] = _Job(order, parts);
    _makeWay();
    unawaited(_work());
    return id;
  }

  /// Nobody waits behind a slice that nobody asked for.
  void _makeWay() {
    if (!_jobs.values.any((job) => job.state == SliceJobState.queued && !job.background)) return;
    for (final job in _jobs.values) {
      if (job.state != SliceJobState.running || !job.background || job.givesWay) continue;
      job.givesWay = true;
      job.run.stop();
    }
  }

  /// One after another, first those somebody waits for.
  Future<void> _work() async {
    if (_working) return;
    _working = true;
    while (!_closed) {
      final waiting = _jobs.values.where((job) => job.state == SliceJobState.queued);
      final next = waiting.where((job) => !job.background).firstOrNull ?? waiting.firstOrNull;
      if (next == null) break;
      next.state = SliceJobState.running;
      await (_run = _slice(next));
    }
    _working = false;
  }

  Future<void> _slice(_Job job) async {
    try {
      final order = job.order, printer = _printerOf(order.printer);
      final done = await _slicer.slice(
        job.run,
        printer: printer,
        filament: _filamentOf(order.filament, printer),
        quality: order.quality,
        settings: order.settings,
        parts: job.parts,
        folder: await _ourFolder(),
      );
      // One that was done just as it was to give way is done all the same.
      if (_closed || (job.run.stopped && !job.givesWay)) {
        _drop(done.file);
        job.state = SliceJobState.cancelled;
        return;
      }
      job
        ..file = done.file
        ..result = done.result.withNotes(done.notes)
        ..state = SliceJobState.done;
    } on SliceStopped {
      if (job.givesWay && !_closed) {
        job
          ..givesWay = false
          ..run = EngineRun()
          ..state = SliceJobState.queued;
      } else {
        job.state = SliceJobState.cancelled;
      }
    } catch (e) {
      job
        ..error = _said(e)
        ..state = SliceJobState.failed;
    }
  }

  /// The words for a code are the server's. Two of them would not be true here.
  static SlicerApiException _said(Object e) => switch (e) {
        SlicerApiException(code: 'too_large', :final message, :final field) when message == kSlicerErrorWords['too_large'] =>
          SlicerApiException('too_large', message: 'This model is too detailed to slice on this device. Slice it with a server.', field: field),
        SlicerApiException() => e,
        FileSystemException() => SlicerApiException('slicer_failed', message: "This device couldn't keep the file: ${e.osError?.message ?? e.message}."),
        _ => SlicerApiException('slicer_failed'),
      };

  Future<Directory> _ourFolder() async {
    final folder = await (_folder ??= _temporaryFolder().then((folder) => folder.createTemp(kSlicerFolder)).then((folder) {
      slicerFoldersInUse.add(folder.path);
      return folder;
    }));
    // The system may clear its temporary files while the app is open.
    return folder.create(recursive: true);
  }

  static void _drop(File? file) => unawaited(file?.delete().then((_) {}, onError: (_) {}));

  _Job _job(String id) => _jobs[id] ?? (throw SlicerApiException('unknown_job', message: 'This slice is no longer there. Slice it again.'));

  @override
  Future<SliceJob> job(String id) async {
    final job = _job(id);
    return SliceJob(state: job.state, error: job.error, result: job.result);
  }

  @override
  Future<void> hurryJob(String id) async {
    _job(id).background = false;
    _makeWay();
  }

  @override
  Future<void> deleteJob(String id) async {
    final job = _jobs.remove(id);
    if (job == null) return;
    job.givesWay = false;
    job.run.stop();
    if (job.state == SliceJobState.queued) job.state = SliceJobState.cancelled;
    _drop(job.file);
  }

  @override
  Future<void> fetchGcode(String jobId, File into, {required int expectedBytes}) async {
    final file = _job(jobId).file;
    if (file == null) throw SlicerApiException('not_ready');
    // Slice is the way on then, not Save.
    if (!await file.exists()) throw SlicerApiException('unknown_job', message: 'This slice is no longer there. Slice it again.');
    try {
      await file.copy(into.path);
      if (await into.length() != expectedBytes) throw SlicerApiException(kShortFile, message: 'The file is not complete, so it was not kept. Slice it again.');
    } catch (e) {
      _drop(into);
      if (e is! FileSystemException) rethrow;
      throw SlicerApiException('disk', message: "This device couldn't read or write the file: ${e.osError?.message ?? e.message}.");
    }
  }

  // ---------------------------------------------------------------------------------------------- what needs a server

  @override
  Future<List<DesignModel>> designModels(OpenDesign design, List<BodyRef> bodies) async => _needsServer();
  @override
  Future<List<BodyState>> designStates(OpenDesign design, List<BodyRef> bodies) async => _needsServer();
  @override
  Future<String> join(List<String> modelIds) async => _needsServer();
  @override
  Future<String> addFile(File file, String kind, {Future<void>? abort}) async => _needsServer();
  @override
  Future<FileSolids?> file(String id) async => _needsServer();
  @override
  Future<void> deleteFile(String id) async => _needsServer();
  @override
  Future<void> fetchModel(String id, File into, {required int triangles}) async => _needsServer();
  @override
  Future<List<WayUpAnswer>> orient({required Object printer, required String modelId}) async => _needsServer();
  @override
  Future<List<({int plate, List<double> matrix})>> arrange({required Object printer, required double gapMm, required List<({SliceItem item, bool keep})> items}) async => _needsServer();

  /// Ends what still runs, and clears away every file.
  @override
  void close() {
    _closed = true;
    for (final job in _jobs.values) {
      job.run.stop();
    }
    _jobs.clear();
    unawaited(_run.whenComplete(() async {
      final folder = await _folder;
      slicerFoldersInUse.remove(folder?.path);
      await folder?.delete(recursive: true);
    }).then((_) {}, onError: (_) {}));
  }
}
