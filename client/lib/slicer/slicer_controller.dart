/// The slicer screen's state, with no widgets: printer, filament, settings, the plates with their parts, the slice and each plate's result.
///
/// Two rules hold it together. Nothing old is ever saved: a result knows what it was sliced from, and [SlicerController.canSave] is false
/// as soon as that is no longer what is on its plate. And answers may come late: every request carries a turn number, and one that has
/// been overtaken is dropped.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../config.dart';
import '../mesh_viewer/mesh_viewer_preferences.dart';
import '../storage/storage_service.dart';
import '../storage/storage_service_factory.dart';
import 'design_file.dart';
import 'design_link.dart';
import 'gcode_layers.dart';
import 'layer_view.dart';
import 'my_profiles.dart';
import 'offline/mains_power.dart';
import 'offline/offline_profiles.dart' show kOfflineIds, whyNotOffline;
import 'offline/offline_settings.dart' show kNotOffline;
import 'part_placement.dart';
import 'place_as.dart';
import 'plate_geometry.dart';
import 'plate_layout.dart';
import 'plates.dart';
import 'print_warnings.dart';
import 'saved_prints.dart';
import 'setting_table.dart';
import 'slice_ahead.dart';
import 'slice_runner.dart';
import 'slicer_api.dart';
import 'slicer_files.dart';
import 'slicer_format.dart';
import 'slicer_part.dart';
import 'slicer_store.dart';
import 'time_ladder.dart';
import 'ways_up.dart';

export 'plate_layout.dart' show CopiesPlan, kMostInAll, kMostOnPlate;
export 'plates.dart' show Plate;
export 'slice_runner.dart' show SlicePhase, kMostSentUnasked;

/// A stop of the time slider as shown. [seconds] is from a real slice when [real], otherwise worked out from others, or not known yet.
typedef TimeStop = ({LadderStop stop, double? seconds, bool real, WarningLevel? level});

/// Printers the owner has printed on and is happy with. All others say "Not tested by us".
const Set<String> kTestedPrinters = {'Creality Ender-3 V2 Neo 0.4 nozzle'};

bool isTestedPrinter(String name) => kTestedPrinters.contains(name);

/// The printer list as shown: the ones we tested first, then the server's own order.
List<PrinterSummary> orderedPrinters(List<PrinterSummary> all) => [
      ...all.where((p) => isTestedPrinter(p.name)),
      ...all.where((p) => !isTestedPrinter(p.name)),
    ];

/// The lines whose words all appear in [query], in any order and however they are written.
List<T> search<T>(List<T> all, String query, String Function(T) text) {
  final words = query.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
  if (words.isEmpty) return all;
  String plain(String s) => s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9.]'), '');
  return [
    for (final item in all)
      if (words.every((w) => text(item).toLowerCase().contains(w) || (plain(w).isNotEmpty && plain(text(item)).contains(plain(w))))) item,
  ];
}

/// The filament to start with, or to move to when a printer cannot use [wanted]: the same kind of plastic, plain PLA before others.
Filament? bestFilament(List<Filament> all, {String? wanted, String? type, String maker = ''}) {
  if (all.isEmpty) return null;
  final exact = all.where((f) => f.id == wanted).firstOrNull;
  if (exact != null) return exact;
  final kind = all.any((f) => f.type == type) ? type : 'PLA';
  final same = all.where((f) => f.type == kind).toList();
  // "Generic PLA", or the one for this nozzle ("Generic PLA 0.2 nozzle"), before "Generic PLA Silk", which prints differently.
  final plain = RegExp('generic ${RegExp.escape('$kind')}( [0-9.]+ nozzle)?\$', caseSensitive: false);
  final generic = same.where((f) => f.name.toLowerCase().contains('generic $kind'.toLowerCase())).toList();
  for (final some in [generic.where((f) => plain.hasMatch(f.name)), generic]) {
    final best = some.where((f) => f.name.startsWith(maker)).firstOrNull ?? some.firstOrNull;
    if (best != null) return best;
  }
  return same.firstOrNull ?? all.first;
}

enum SlicerStage { loading, unavailable, ready }

/// What the part's tools show. Dragging the part always moves it.
enum PartTool { move, turn, layFlat, size, copies }

/// How copies are asked for.
enum CopyWay { number, grid, fill }

/// [count] more parts; or a grid of [across] by [back], [gap] mm apart, that the part itself is one of.
typedef CopyChoice = ({CopyWay way, int count, int across, int back, double gap});

typedef ModelLoader = Future<LoadedModel> Function({
  required String path,
  required String name,
  required String extension,
  required ModelUnit unit,
  required Directory folder,
  required int maxDrawnTriangles,
  ModelPose? pose,
});

typedef ModelReopener = Future<LoadedModel> Function(File stl, {required String name, required ModelUnit unit, required int maxDrawnTriangles});

/// What is chosen: all of it changes at once, when the server has answered for all of it.
class _Setup {
  const _Setup({required this.printer, required this.filaments, required this.filament, required this.quality, required this.defaults}) : fromPrint = false;

  _Setup.saved(SavedSetup saved)
      : printer = saved.printer,
        filaments = [saved.filament],
        filament = saved.filament,
        quality = saved.quality,
        defaults = saved.defaults,
        fromPrint = true;

  /// Out of a saved print, with no server to ask: it has only the filament that was chosen.
  final bool fromPrint;
  final PrinterDetails printer;
  final List<Filament> filaments;
  final Filament filament;
  final PrintQuality quality;
  final SlicerDefaults defaults;
}

/// What came of trying [values]: [what] is everything the slice was made of, and [jobId] still on the server.
typedef SliceTrial = ({Map<String, Object> values, String what, SliceResult result, String jobId, Duration took});

/// Codes that say there is no server to slice with, whatever is asked of it.
const Set<String> kServerGone = {kNoServer, kNoAnswer, kKeyRefused, kNoSlicer, kBadAnswer, 'not_installed'};

/// [SlicerController.offline] and [SlicerController.setupProblem] have this code when only the server knows the printer.
const String kOnlyOnServer = 'only_on_server';

typedef _Wanted = ({String printer, String? filament, String? quality});

/// With no server, or one that does not answer.
const String kFilesNeedServer = 'STEP, IGES and DIDSA files need a DIDSA server.';

/// Which solids of a file to put on the plate, by their places in the list, and what is to become of them when there are several.
typedef SolidChoice = ({List<int> chosen, PlaceAs placeAs});

class SlicerController extends ChangeNotifier {
  SlicerController({
    required SlicerApi api,
    SlicerApi? offlineApi,
    bool Function() onMains = onMainsPower,
    SlicerStore? store,
    Duration pollEvery = const Duration(milliseconds: 700),
    Duration patience = const Duration(minutes: 2),
    Duration pause = const Duration(milliseconds: 500),
    Duration bigFrom = const Duration(seconds: 10),
    ModelLoader? loader,
    ModelReopener? reopener,
    this.prints,
    Duration saveAfter = const Duration(milliseconds: 700),
    Duration designPause = const Duration(seconds: 10),
    Future<Directory> Function()? temporaryFolder,
    Future<GcodeLayers> Function(String path)? layerReader,
    StorageService Function()? projectFiles,
  })  : _projectFiles = projectFiles ?? createStorageService,
        _readLayers = layerReader ?? readGcodeFile,
        store = store ?? SlicerStore(),
        _server = api,
        _device = offlineApi,
        _onMains = onMains,
        _pollEvery = pollEvery,
        _patience = patience,
        _pause = pause,
        _bigFrom = bigFrom,
        _loader = loader ?? loadModel,
        _reopener = reopener ?? reopenModel,
        _saveAfter = saveAfter,
        _designPause = designPause,
        _temporaryFolder = temporaryFolder ?? getTemporaryDirectory {
    _use(api);
  }

  /// The server's slicer, and the app's own. Null when the app is to do without its own.
  final SlicerApi _server;
  final SlicerApi? _device;
  final Duration _pollEvery, _patience, _pause, _bigFrom;

  /// Whichever of the two slices now. Another one only through [_switchTo].
  SlicerApi get api => _api;
  late SlicerApi _api;

  void _use(SlicerApi api) {
    _api = api;
    _runner = SliceRunner(api, pollEvery: _pollEvery, patience: _patience);
    _ahead = SliceAhead(_runner, onChange: _notify, pause: _pause, bigFrom: _bigFrom);
  }

  final SlicerStore store;
  late SliceRunner _runner;

  /// Those of before, which may still have something to tell their server.
  final List<SliceRunner> _retired = [];
  final ModelLoader _loader;
  final ModelReopener _reopener;
  final StorageService Function() _projectFiles;
  final Future<Directory> Function() _temporaryFolder;
  final Future<GcodeLayers> Function(String path) _readLayers;

  /// The system's own, for files on their way out of the app.
  Future<Directory> temporaryFolder() => _temporaryFolder();

  /// The time slider's slices, and every finished one.
  late SliceAhead _ahead;

  bool _disposed = false;
  Future<Directory>? _folder;

  // ---------------------------------------------------------------------------------------------- printer, filament, quality

  SlicerStage stage = SlicerStage.loading;

  /// What slices now, for the credits: whichever made the result on the screen, since a change of slicer drops every result.
  SlicerInfo? info;

  /// The app slices by itself, without a server.
  bool get onDevice => _device != null && identical(_api, _device);

  /// Why it does, or why the server could not be used the last time it was tried.
  SlicerApiException? serverProblem;

  /// The app could slice by itself, but the server is chosen. To be offered when that has gone.
  bool get offersDevice => _device != null && !onDevice;

  String get _here => onDevice ? 'the offline slicer' : 'this server';

  /// Everything the other one made or was making is dropped: it is of printers that this one does not have.
  void _switchTo(SlicerApi to) {
    if (identical(to, _api)) return;
    _stopSlice();
    if (_arranging case final run?) _runner.stop(run);
    _arranging = null;
    _search?.stop();
    _ahead.close();
    _runner.retire();
    _retired.add(_runner);
    for (final plate in {..._plates, for (final step in [..._undo, ..._redo]) for (final p in step.layout.plates) p.plate}) {
      plate
        ..dropResult()
        ..forgetSupports()
        ..problem = null
        ..cancelled = false;
    }
    for (final model in {..._models, for (final part in _allParts) part.model}) {
      model.modelId = null;
    }
    _layers = null;
    _lastRead = null;
    _use(to);
  }
  List<PrinterSummary> printers = const [];

  /// What the slicer in use says it can do. Empty when it did not say.
  Set<String> _features = const {};
  _Setup? _setup;
  _Wanted? _wanted;
  int _setupTurn = 0;

  /// Why this plate cannot be sliced as it is: the server cannot be used, or the app is on its own and only the server knows the printer
  /// ([kOnlyOnServer]). It can be looked at and changed.
  SlicerApiException? offline;

  /// What went wrong while getting printers, filaments or settings. [retrySetup] tries again.
  SlicerApiException? setupProblem;

  PrinterDetails? get printer => _setup?.printer;
  List<Filament> get filaments => _setup?.filaments ?? const [];
  Filament? get filament => _setup?.filament;
  PrintQuality? get quality => _setup?.quality;

  /// How thick one wall is, about.
  double get wallLineMm => _defaultsNow?.wallLineMm ?? 0.4;

  /// True while a new printer, filament or quality is being fetched. The old one stays on the screen until then.
  bool get settingUp => _wanted != null && setupProblem == null;

  /// Whether the printer's own list entry says its start code can be read in full.
  bool get printerFullyCheckable => printers.where((p) => p.id == (printer?.own?.base ?? printer?.id)).firstOrNull?.checked ?? true;

  // The user's own.

  List<MyPrinter> get myPrinters => store.myPrinters;
  List<MyFilament> get myFilaments => store.myFilaments;

  /// Whether this server takes printers and filaments of the user's own.
  bool get takesOwn => offline == null && _features.contains(kOwnProfilesFeature);

  /// Those that came with the print on the plate, and may not be on this device any more. The device's own come first: they may have been put right.
  MyPrinter? _printsPrinter;
  MyFilament? _printsFilament;

  MyPrinter? _myPrinter(String? id) => myPrinters.where((p) => p.id == id).firstOrNull ?? (_printsPrinter?.id == id ? _printsPrinter : null);
  MyFilament? _myFilament(String? id) => myFilaments.where((f) => f.id == id).firstOrNull ?? (_printsFilament?.id == id ? _printsFilament : null);

  /// Whether [id] can be asked for: a printer of the server's, or of the user's own.
  bool _hasPrinter(String? id) =>
      printers.any((p) => p.id == id) || (_features.contains(kOwnProfilesFeature) && switch (_myPrinter(id)) { null => false, final own => !onDevice || whyNotOffline(own) == null });

  /// The user's own printers to choose from.
  List<MyPrinter> get myPrintersHere => _features.contains(kOwnProfilesFeature) ? [for (final p in myPrinters) if (_hasPrinter(p.id)) p] : const [];

  /// The filaments of the user's own that are based on one of [all].
  List<Filament> _ownAmong(List<Filament> all) {
    if (!_features.contains(kOwnProfilesFeature)) return const [];
    final mine = myFilaments, guest = _printsFilament;
    return [
      for (final own in [...mine, if (guest != null && mine.every((f) => f.id != guest.id)) guest])
        if (all.where((f) => f.id == own.base).firstOrNull case final base?) Filament.ofOwn(own, base),
    ];
  }

  /// Asks the server whether it will have [one], with what is chosen now. Throws a [SlicerApiException] when not.
  Future<void> tryMine(MyProfile one) async {
    switch (one) {
      case MyPrinter():
        if (!one.confirmed) throw SlicerApiException('not_confirmed', message: 'Confirm its size and highest temperatures first.');
        await api.ownPrinter(one);
      case MyFilament():
        final setup = _setup;
        if (setup != null) await api.defaults(printer: setup.printer.sent, filament: one.toOrder(), quality: setup.quality.id);
    }
  }

  bool usesMine(MyProfile one) => switch (one) {
        MyPrinter() => (_wanted?.printer ?? _setup?.printer.id) == one.id || _setup?.printer.id == one.id,
        MyFilament() => (_wanted?.filament ?? _setup?.filament.id) == one.id || _setup?.filament.id == one.id,
      };

  /// Adds it, or changes the one with its id. What is chosen now changes with it.
  Future<void> keepMine(MyProfile one) async {
    if (one is MyPrinter && !one.confirmed) return;
    await store.keepMine(one);
    if (_disposed) return;
    await _afterMine(changed: usesMine(one));
  }

  /// False when it is chosen just now, and so has to stay.
  Future<bool> dropMine(MyProfile one) async {
    if (usesMine(one)) return false;
    await store.dropMine(one);
    if (!_disposed) await _afterMine();
    return true;
  }

  Future<void> _afterMine({bool changed = false}) async {
    final now = _wanted ?? _current, setup = _setup;
    if (offline != null || setup == null || setup.fromPrint || now == null) return _notify();
    if (changed) {
      await _choose(now);
      return;
    }
    final all = [for (final f in setup.filaments) if (f.own == null) f];
    _setup = _Setup(printer: setup.printer, filaments: [...all, ..._ownAmong(all)], filament: setup.filament, quality: setup.quality, defaults: setup.defaults);
    _notify();
  }

  /// Begins, or begins again, with the server's slicer. The first time, and only then, the app's own takes its place by itself when there is
  /// no server. Later it is offered ([offersDevice]), and the way back is asked for too: see [lookForServer].
  ///
  /// With [printer], for that one instead of the one there is: how to get away from a printer that this server fails over. [device]: with the
  /// app's own slicer, because the user said so.
  Future<void> start({String? printer, bool device = false}) async {
    final turn = ++_setupTurn, before = stage, from = device ? _device! : _server;
    // Back at the server with nothing on the plate: as the user left it there, and not as it was without it.
    final afresh = _setup != null && _setupOfDevice && !device && printer == null && !hasParts;
    final settings = (changed: _changed, elsewhere: _elsewhere, rung: _rung, priority: _priority);
    stage = SlicerStage.loading;
    setupProblem = null;
    _notify();
    try {
      await store.load();
      if (!device && !ApiConfig.isConfigured) throw SlicerApiException(kNoServer);
      final about = await from.info();
      if (!about.available) throw SlicerApiException('not_installed');
      // Only for what may be offered: a server that does not say is no reason to stop. Nor to put the user's own printer aside: if it cannot take
      // one, it says so when asked.
      final can = await from.features().then((all) => all, onError: (_) => const {kOwnProfilesFeature});
      final found = await from.printers();
      if (_disposed || turn != _setupTurn) return;
      if (found.isEmpty) throw SlicerApiException(kBadAnswer);
      _switchTo(from);
      if (!device) {
        serverProblem = null;
        serverIsBack = false;
      }
      info = about;
      _features = can;
      printers = orderedPrinters(found);
    } on SlicerApiException catch (e) {
      if (_disposed || turn != _setupTurn) return;
      if (onDevice) {
        // The app goes on by itself, as it was.
        serverProblem = e;
        serverIsBack = false;
        stage = _setup != null ? SlicerStage.ready : before == SlicerStage.loading ? SlicerStage.unavailable : before;
        _wanted = null;
        if (stage == SlicerStage.unavailable) setupProblem = _onlyOnServer(store.choice.printerName);
        return _notify();
      }
      return _withoutServer(e);
    }
    if (device) return _startOnDevice(printer, turn);
    final bool? done;
    if (afresh) _replaced = _instead = null;
    if (_setup case final here? when !afresh) {
      // What is on the screen stays. It is kept first: this server may not have its printer.
      final kept = await _keep();
      if (_disposed || turn != _setupTurn) return;
      _replaced = null;
      if (printer == null) {
        done = await _restore(here, fresh: true, quiet: kept);
      } else {
        done = await _choose((printer: printer, filament: here.filament.id, quality: null), made: _idsOf(here), type: here.filament.type, fresh: true);
      }
      if (done == true) _sayReplaced();
    } else {
      final saved = store.choice;
      final myPrinter = _myPrinter(saved.printer), myFilament = _myFilament(saved.filament);
      String? there(String? id) => printers.any((p) => p.id == id) ? id : null;
      // A printer or filament of the user's own that this server cannot take: the one it is based on comes nearest.
      final from = _hasPrinter(saved.printer) ? saved.printer : there(myPrinter?.base), known = from != null;
      _changed = known ? Map.of(saved.changed) : {};
      _elsewhere = {};
      _rung = known ? saved.rung.clamp(kSlowestRung, kFastestRung) : 0;
      _priority = _priorityNamed(saved.matters);
      var wanted = (printer: from ?? printers.first.id, filament: _features.contains(kOwnProfilesFeature) ? saved.filament : myFilament?.base ?? saved.filament, quality: known ? saved.quality : null);
      final made = known ? (printer: saved.printer!, filament: saved.filament, quality: saved.quality) : wanted;
      var first = await _choose(wanted, made: made);
      if (first == false && _refusesMine && myFilament != null && wanted.filament == myFilament.id) first = await _choose(wanted = (printer: wanted.printer, filament: myFilament.base, quality: wanted.quality), made: made);
      final other = there(myPrinter?.base == wanted.printer ? null : myPrinter?.base) ?? printers.where((p) => p.id != wanted.printer).firstOrNull?.id;
      // The screen without a printer has no way to choose another, so one that this server can never set up must not be asked for each time.
      if (first == false && other != null && (_refusesMine && _myPrinter(wanted.printer) != null || const {'unknown_printer', 'unknown_quality', 'unknown_filament', 'no_profile'}.contains(setupProblem!.code))) {
        done = await _choose((printer: other, filament: wanted.filament, quality: null), made: made);
        final not = printers.where((p) => p.id == wanted.printer).firstOrNull;
        if (done == true) _instead = (what: _thePrinter, was: not?.name ?? _myPrinter(wanted.printer)?.name ?? 'Your printer', now: _setup!.printer.name, print: null, setup: _current!);
      } else {
        done = first;
        final now = _setup;
        if (done == true && now != null) {
          if (myPrinter != null && now.printer.id != myPrinter.id) {
            _instead = (what: _thePrinter, was: myPrinter.name, now: now.printer.name, print: null, setup: _current!);
          } else if (myFilament != null && now.filament.id != myFilament.id) {
            _instead = (what: (it) => (it.printer, it.filament ?? ''), was: myFilament.name, now: now.filament.name, print: null, setup: _current!);
          }
        }
      }
    }
    if (_disposed || done == null) return;
    if (!done) {
      // What is still there was set up without the server, and gets its own settings back.
      if (afresh) {
        _changed = settings.changed;
        _elsewhere = settings.elsewhere;
        _rung = settings.rung;
        _priority = settings.priority;
      }
      return _withoutServer(setupProblem!);
    }
    _notify();
    await _comeBack();
  }

  /// The app's own slicer is in use from now on. The plate comes first: it says which printer it was made for, and if only the server knows
  /// that one, it is said, and nothing else is chosen in its place.
  Future<void> _startOnDevice(String? printer, int turn) async {
    if (_setup == null) await _showSaved();
    if (_disposed || turn != _setupTurn) return;
    final bool? done;
    if (_setup case final here?) {
      final kept = await _keep();
      if (_disposed || turn != _setupTurn) return;
      _replaced = _instead = null;
      if (printer != null) {
        done = await _choose((printer: printer, filament: here.filament.id, quality: null), made: _idsOf(here), type: here.filament.type, fresh: true);
      } else if (_whyNotHere(here.printer) case final why?) {
        return _goOffline(why);
      } else {
        done = await _restore(here, fresh: true, quiet: kept);
        if (done == true) _sayReplaced();
      }
    } else {
      final saved = store.offlineChoice, server = store.choice;
      final known = _hasPrinter(saved.printer);
      if (printer == null && !known && server.printer != null) {
        // They have a printer. It would be wrong to go on with another one without a word.
        setupProblem = _onlyOnServer(server.printerName);
        stage = SlicerStage.unavailable;
        return _notify();
      }
      final chosen = printer ?? (known ? saved.printer! : printers.first.id);
      final asSaved = known && chosen == saved.printer;
      _changed = asSaved ? Map.of(saved.changed) : {};
      _elsewhere = {};
      _rung = asSaved ? saved.rung.clamp(kSlowestRung, kFastestRung) : 0;
      _priority = _priorityNamed(saved.matters);
      done = await _choose((printer: chosen, filament: saved.filament, quality: asSaved ? saved.quality : null));
    }
    if (_disposed || done != false) return;
    // Its own printers cannot fail; one of the user's own can.
    final problem = setupProblem;
    if (_setup != null) return problem == null ? null : _goOffline(problem);
    stage = SlicerStage.unavailable;
    _notify();
  }

  /// The user wants the app to slice by itself, now that the server has gone.
  Future<void> useDevice() {
    // Kept, so that the way back to the server stays on the screen.
    serverProblem = [offline, setupProblem, sliceProblem].nonNulls.where((e) => kServerGone.contains(e.code)).firstOrNull ?? serverProblem;
    return start(device: true);
  }

  /// While the app slices by itself: the server can be used again. Whoever is asked decides.
  bool serverIsBack = false;

  /// Tries the server again after something about it was changed. When there is a result on the screen that would go, or one on
  /// its way, it only says so.
  Future<void> lookForServer() async {
    if (!onDevice || !slicing && !_plates.any((plate) => plate.result != null)) return start();
    try {
      if (!ApiConfig.isConfigured) throw SlicerApiException(kNoServer);
      serverIsBack = (await _server.info()).available;
      serverProblem = serverIsBack ? null : SlicerApiException('not_installed');
    } on SlicerApiException catch (e) {
      serverIsBack = false;
      serverProblem = e;
    }
    _notify();
  }

  /// Why the app cannot slice for [printer] by itself, or null.
  SlicerApiException? _whyNotHere(PrinterDetails printer) {
    final own = _myPrinter(printer.id) ?? printer.own;
    if (own == null) return printers.any((p) => p.id == printer.id) ? null : _onlyOnServer(printer.name);
    final why = whyNotOffline(own);
    return why == null ? null : SlicerApiException(kOnlyOnServer, message: '${own.name} can\'t be used here. $why');
  }

  static SlicerApiException _onlyOnServer(String? name) =>
      SlicerApiException(kOnlyOnServer, message: '${name ?? 'The printer you chose'} is only on the server. The offline slicer has settings of its own, for other printers.');

  /// What was set by hand and would be lost with [printer], which is another one, each with what happens instead. To be asked before it is
  /// chosen. The same rules as in [_dropSettingsThatNoLongerFit].
  Future<Map<String, String>> lostWith(String printer) async {
    final own = _myPrinter(printer), out = <String, String>{};
    final details = await (own == null ? _api.printer(printer) : _api.ownPrinter(own));
    final filament = bestFilament(await _api.filaments(details.sent), type: _setup?.filament.type);
    if (filament == null) return const {};
    final all = await _api.defaults(printer: details.sent, filament: filament.sent, quality: details.defaultQuality);
    for (final MapEntry(key: name, :value) in _changed.entries) {
      final usual = all.settings[name], offered = all.more[name];
      final String instead;
      if (usual == null && (offered == null || !offered.takes(value))) {
        final back = offered == null && _staysWithPrint(name) ? ' What you set comes back when you slice on the server again.' : '';
        instead = '${kNotOffline[name] ?? 'It can\'t be set to that here.'}$back';
      } else if ((_goesWithFilament(name) || _goesWithQuality(name)) && (usual ?? offered!.value) != value) {
        instead = 'It goes back to what is usual for the new printer.';
      } else {
        continue;
      }
      out[aboutSetting(name)?.label ?? name.replaceAll('_', ' ')] = instead;
    }
    if (_rung != 0) out['Print time'] = 'The slider goes back to the middle.';
    return out;
  }

  /// The server failed while starting: a plate is shown all the same, the one on the screen or the last one kept. With nothing on the
  /// screen yet, the app slices by itself.
  Future<void> _withoutServer(SlicerApiException e) async {
    final turn = _setupTurn;
    if (_setup == null && _device != null && kServerGone.contains(e.code)) {
      serverProblem = e;
      return start(device: true);
    }
    if (_setup == null) await _showSaved();
    if (_disposed || turn != _setupTurn) return;
    if (_setup != null && hasParts) return _goOffline(e);
    setupProblem = e;
    _wanted = null;
    stage = SlicerStage.unavailable;
    _notify();
  }

  void _goOffline(SlicerApiException e) {
    offline = e;
    if (!onDevice) _features = const {};
    setupProblem = null;
    _wanted = null;
    stage = SlicerStage.ready;
    _notify();
  }

  /// The server answered, and will not have what was asked for: something of the user's own may be the reason.
  bool get _refusesMine => setupProblem != null && !const {kNoAnswer, kKeyRefused, kNoServer, kNoSlicer, kBadAnswer}.contains(setupProblem!.code);

  static Object _thePrinter(_Wanted it) => it.printer;

  /// What a restored print has that this server does not, what it got, and that in words. `what` picks which of the choices was replaced.
  ({Object Function(_Wanted) what, String was, String now, String print})? _replaced;

  /// The same, for the user to read. [print] is null when no print was made with it.
  ({Object Function(_Wanted) what, String was, String now, String? print, _Wanted setup})? _instead;

  /// That something else is chosen than what was asked for. For as long as it is, or until the user has read it: another printer stays another
  /// printer when only the filament is changed.
  String? get setupNotice {
    final instead = _instead, now = _current;
    if (instead == null || now == null) return null;
    if (instead.what(now) != instead.what(instead.setup)) return null;
    return (now == instead.setup ? instead.print : null) ?? "${instead.was} can't be used on $_here. ${instead.now} is chosen instead.";
  }

  /// Only [_sayGone] uses it, which tells its notice from the others.
  static Object _wholeSetup(_Wanted it) => it;

  /// The notice is about settings that wait for a slicer that has them. They can be forgotten instead: [forgetWaiting].
  bool get saysSettingsWait => _instead?.what == _wholeSetup && _elsewhere.isNotEmpty;

  /// The print is to be as this slicer makes it, here and anywhere else.
  void forgetWaiting() {
    if (_elsewhere.isEmpty) return;
    _elsewhere = {};
    if (_instead?.what == _wholeSetup) _instead = null;
    _afterChange();
  }

  void dropSetupNotice() {
    _instead = null;
    _notify();
  }

  /// The print it speaks of has gone, but not what was chosen.
  void _noticeWithoutPrint() {
    if (_instead case final it?) _instead = (what: it.what, was: it.was, now: it.now, print: null, setup: it.setup);
  }

  void _sayReplaced() {
    final it = _replaced;
    _instead = it == null ? null : (what: it.what, was: it.was, now: it.now, print: hasParts ? it.print : null, setup: _current!);
  }

  bool _restoring = false;

  /// What is set up now, when nobody chose it: the server's printer takes the place of one that only the app has, or the last plate came back by
  /// itself. What the user did choose stays remembered until they change something.
  String? _notChosen;

  String _asChosen() => jsonEncode([_current!.printer, _current!.filament, _current!.quality, _changed, _rung, _priority.name]);

  /// Sets up the printer, filament and quality of [made], or what comes nearest on this server: [_replaced] says so. The settings are [made]'s
  /// already. False when the server failed, null when something else was chosen meanwhile. Not [picked]: see [_notChosen].
  Future<bool?> _restore(_Setup made, {bool fresh = false, bool quiet = false, bool picked = true}) async {
    final ids = _idsOf(made);
    _replaced = null;
    _printsPrinter = made.printer.own;
    _printsFilament = made.filament.own;
    _gone = const [];
    if (!fresh && offline == null && _wanted == null && _current == ids && MyProfile.same(_setup!.printer.own, _myPrinter(ids.printer)) && MyProfile.same(_setup!.filament.own, _myFilament(ids.filament))) {
      _dropSettingsThatNoLongerFit(ids, made);
      if (!picked) _notChosen = _asChosen();
      _sayGone();
      return true;
    }
    final others = [for (final p in printers) if (p.id != ids.printer) p.id], here = _setup?.printer.id, base = made.printer.own?.base;
    // One made with the app's own slicer: the server's printer the user had chosen comes before the first of its list.
    final usual = onDevice ? null : store.choice.printer;
    final instead = others.contains(base) ? base : here != ids.printer && _hasPrinter(here) ? here : usual != ids.printer && _hasPrinter(usual) ? usual : others.firstOrNull;
    _restoring = true;
    bool? done = false;
    if (_hasPrinter(ids.printer)) done = await _choose(ids, made: ids, by: made, type: made.filament.type, fresh: fresh, quiet: quiet, picked: picked);
    final plain = made.filament.own?.base ?? ids.filament;
    if (done == false && plain != ids.filament && _refusesMine) done = await _choose((printer: ids.printer, filament: plain, quality: ids.quality), made: ids, by: made, type: made.filament.type, fresh: fresh, quiet: quiet, picked: picked);
    // Not for a server that gives no answer: then the print is better off as it is.
    if (done == false && instead != null && (setupProblem == null || !const {kNoAnswer, kKeyRefused, kNoServer}.contains(setupProblem!.code))) {
      final ofDevice = !onDevice && (base ?? ids.printer).startsWith(kOfflineIds);
      Future<bool?> standIn(String id) {
        final theirs = ofDevice && id == usual;
        return _choose((printer: id, filament: setupProblem == null ? ids.filament : plain, quality: null),
            made: ids, by: made, type: made.filament.type, rather: theirs ? store.choice.filament : null, fresh: fresh, quiet: quiet, picked: picked && !theirs);
      }

      done = await standIn(instead);
      // One of the user's own, which this server will not have: then one of the server's.
      final own = _myPrinter(instead)?.base, next = others.contains(own) ? own : others.firstOrNull;
      if (done == false && own != null && next != null && _refusesMine) done = await standIn(next);
    }
    _restoring = false;
    if (done != true) return done;
    final now = _setup!, plastic = now.filament.id == ids.filament ? '' : ', with ${now.filament.name} instead of ${made.filament.name}';
    if (now.printer.id != ids.printer) {
      _replaced = (what: _thePrinter, was: made.printer.name, now: now.printer.name, print: "This print was made for ${made.printer.name}, which can't be used on $_here. It is shown for ${now.printer.name}$plastic.");
    } else if (plastic.isNotEmpty) {
      _replaced = (what: (it) => (it.printer, it.filament ?? ''), was: made.filament.name, now: now.filament.name, print: "This print was made with ${made.filament.name}, which $_here doesn't have. It is shown with ${now.filament.name}.");
    } else if (now.quality.id != ids.quality) {
      _replaced = (what: (it) => it, was: made.quality.name, now: now.quality.name, print: "This print was made with ${made.quality.name}, which $_here doesn't have. It is shown with ${now.quality.name}.");
    }
    _sayGone();
    return true;
  }

  /// What was set by hand, and this server does not have.
  List<String> _gone = const [];

  /// Of a print whose printer and filament are there. With another printer there is enough to read already.
  void _sayGone() {
    if (_gone.isEmpty || _replaced != null) return;
    final names = _gone.map((name) => aboutSetting(name)?.label ?? name.replaceAll('_', ' ')).join(', ');
    _replaced = (what: _wholeSetup, was: 'Some of the settings ($names)', now: 'What the printer usually has', print: "This print was made with settings that can't be used on $_here, and are left out: $names.");
  }

  Future<void> choosePrinter(String id) async {
    final now = _wanted ?? _current;
    if (now?.printer == id || _restoring) return;
    // The server was there, but failed over the printer on the screen.
    if (offline != null) return printers.isEmpty ? null : start(printer: id, device: onDevice);
    await _choose((printer: id, filament: now?.filament, quality: null));
  }

  Future<void> chooseFilament(String id) async {
    final now = _wanted ?? _current;
    if (now == null || now.filament == id || _fixed) return;
    await _choose((printer: now.printer, filament: id, quality: now.quality));
  }

  Future<void> chooseQuality(String id) async {
    final now = _wanted ?? _current;
    if (now == null) return;
    // Chosen again: back to that quality's own layer height.
    if (now.quality == id) return resetSetting(SettingName.layerHeight);
    if (_fixed) return;
    await _choose((printer: now.printer, filament: now.filament, quality: id));
  }

  /// No other filament or quality now: there is no server to ask, or a saved print is getting its own.
  bool get _fixed => offline != null || _restoring;

  Future<void> retrySetup() async {
    final wanted = _wanted;
    if (stage != SlicerStage.ready || wanted == null) return start(device: onDevice);
    await _choose(wanted);
  }

  /// Gives up on a choice that could not be fetched, and stays with what is on the screen.
  void dropSetupProblem() {
    _setupTurn++;
    _wanted = null;
    setupProblem = null;
    _notify();
  }

  /// Whether what is chosen was chosen for the app's own slicer.
  bool _setupOfDevice = false;

  static _Wanted _idsOf(_Setup setup) => (printer: setup.printer.id, filament: setup.filament.id, quality: setup.quality.id);
  _Wanted? get _current => _setup == null ? null : _idsOf(_setup!);

  /// False when the server failed: [setupProblem] says why. Null when something else was chosen meanwhile. [made] is what the settings by hand
  /// were set for, when that is not what is on the screen, and [type] its plastic. [fresh]: perhaps another server than the last time.
  /// [quiet]: this alone is no reason to write the saved print again, but what the user did meanwhile is. [rather]: the filament to take of
  /// those of the same plastic, when [wanted]'s is not there. Not [picked]: see [_notChosen].
  Future<bool?> _choose(_Wanted wanted, {_Wanted? made, _Setup? by, String? type, String? rather, bool fresh = false, bool quiet = false, bool picked = true}) async {
    final turn = ++_setupTurn;
    _wanted = wanted;
    setupProblem = null;
    _notify();
    try {
      final before = _setup;
      final own = _myPrinter(wanted.printer);
      if (own != null && !onDevice && own.base.startsWith(kOfflineIds)) throw SlicerApiException('unknown_printer', message: '${own.name} is based on a printer of the offline slicer, which the server does not know. Choose another.');
      if (own != null && !_features.contains(kOwnProfilesFeature)) throw SlicerApiException('unknown_printer', message: "This server can't use printers of your own. Update it, or choose another.");
      final samePrinter = before != null && !fresh && !before.fromPrint && before.printer.id == wanted.printer && MyProfile.same(before.printer.own, own);
      final details = samePrinter ? before.printer : await (own == null ? api.printer(wanted.printer) : api.ownPrinter(own));
      final theirs = samePrinter ? [for (final f in before.filaments) if (f.own == null) f] : await api.filaments(details.sent);
      final all = [...theirs, ..._ownAmong(theirs)];
      final plastic = type ?? before?.filament.type;
      final theirUsual = all.any((f) => f.id == wanted.filament) ? null : all.where((f) => f.id == rather && f.type == plastic).firstOrNull;
      final chosen = theirUsual ?? bestFilament(all, wanted: wanted.filament, type: plastic, maker: details.maker);
      final quality = details.qualities.where((q) => q.id == wanted.quality).firstOrNull ??
          details.qualities.where((q) => q.id == details.defaultQuality).firstOrNull ??
          details.qualities.firstOrNull;
      if (details.outline.length < 3 || chosen == null || quality == null) {
        throw SlicerApiException('no_profile', message: 'The slicer has no filament or print settings for this printer. Choose another.');
      }
      final defaults = await api.defaults(printer: details.sent, filament: chosen.sent, quality: quality.id);
      if (_disposed || turn != _setupTurn) return null;
      final unsaved = _unsaved;
      final next = _Setup(printer: details, filaments: all, filament: chosen, quality: quality, defaults: defaults);
      _movePartsToPlateOf(next.printer);
      _setup = next;
      _setupOfDevice = onDevice;
      if (!samePrinter) _rules = PlateRules(next.printer);
      _wanted = null;
      offline = null;
      stage = SlicerStage.ready;
      _dropSettingsThatNoLongerFit(made ?? (before == null ? wanted : _idsOf(before)), by ?? before);
      if (!picked) _notChosen = _asChosen();
      _afterChange();
      if (quiet) _unsaved = unsaved;
      return true;
    } on SlicerApiException catch (e) {
      if (_disposed || turn != _setupTurn) return null;
      // A slicer that is there, but not the way in for these: it is older than they are.
      final mine = _myPrinter(wanted.printer) != null || _myFilament(wanted.filament) != null;
      setupProblem = mine && e.code == kNoSlicer ? SlicerApiException('unknown_printer', message: "This server can't use printers and filaments of your own. Update it, or choose another.") : e;
      _notify();
      return false;
    }
  }

  /// A part stays where it was, measured from the middle of the plate.
  void _movePartsToPlateOf(PrinterDetails next) {
    final before = _setup?.printer;
    if (before == null || (before.id == next.id && MyProfile.same(before.own, next.own))) return;
    // A drag still under way goes back to where it began, and moves with the rest.
    if (_dragged case final drag?) drag.part.placement = drag.from;
    _dragged = null;
    final from = PlateBounds.of(before.outline).centre, to = PlateBounds.of(next.outline).centre;
    Placement moved(Placement p) => p.movedTo(p.x + to.x - from.x, p.y + to.y - from.y);
    for (final part in _allParts) {
      part.placement = moved(part.placement);
    }
    for (final steps in [_undo, _redo]) {
      steps.setAll(0, [for (final s in steps.toList()) (layout: s.layout.moved(moved), supports: s.supports, before: s.before, after: s.after)]);
    }
  }

  // ---------------------------------------------------------------------------------------------- settings

  /// What the user set by hand. One that the time slider moves ([kLadderSettings]) is locked by being here, also at its usual value.
  Map<String, Object> _changed = {};

  /// Set by hand for this print, but the slicer in use has no such setting. They are used again as soon as one has.
  Map<String, Object> _elsewhere = {};

  /// Whether a setting that the slicer lacks is worth keeping: one for a filament or a quality would go with a change of printer anyway.
  static bool _staysWithPrint(String name) => aboutSetting(name)?.chosenFor == SettingFor.part;

  /// Every setting as it will be sent: the profile's, what the slider makes of them, and what was set by hand.
  Map<String, Object> get settings => _settingsAt(_stop);
  Map<String, Object> _settingsAt(LadderStop? stop) => {...?_setup?.defaults.settings, ...?stop?.settings, ..._changed};

  Object? setting(String name) => _changed[name] ?? _stop?.settings[name] ?? defaultFor(name);
  double number(String name) => (setting(name) as num?)?.toDouble() ?? 0;

  /// What it is when nobody sets it. Some move with another setting.
  Object? defaultFor(String name) {
    final all = _setup?.defaults, offered = all?.more[name];
    if (all == null || offered == null) return all?.settings[name];
    if (offered.leastMm case final least?) return _solidLayers(offered, least);
    final own = offered.value, leader = aboutSetting(name)?.follows;
    if (leader == null || own is! num) return own;
    final now = setting(leader), was = all.settings[leader] ?? all.more[leader]?.value;
    if (now is! num || was is! num || was <= 0 || now == was) return own;
    return math.min(own * now / was, math.max(offered.high!, own));
  }

  /// The slicer lays as many as make up the profile's least thickness: more of them when they are thinner.
  int _solidLayers(OfferedSetting offered, double least) {
    final layer = number(SettingName.layerHeight), said = offered.atLeast ?? 0;
    return said <= 0 || layer <= 0 ? said : math.max(said, (least / layer - 1e-6).ceil());
  }

  /// Every setting this server has for what is chosen, as far as this app knows them.
  List<SettingAbout> get allSettings {
    final all = _setup?.defaults;
    return [for (final about in kSettingTable) if (all != null && (all.settings.containsKey(about.name) || all.more.containsKey(about.name))) about];
  }

  OfferedSetting? offeredFor(String name) => _setup?.defaults.more[name];

  /// The profile's figures, but for the width of a wall when the lines were changed.
  SlicerDefaults? get _defaultsNow {
    const outer = 'outer_wall_line_mm', inner = 'inner_wall_line_mm';
    final all = _setup?.defaults;
    if (all == null || !(_changed.containsKey(outer) || _changed.containsKey(inner))) return all;
    // Not by [setting], which asks the ladder, which asks this.
    return switch ((_changed[outer] ?? all.more[outer]?.value, _changed[inner] ?? all.more[inner]?.value)) { (final num a, final num b) => all.withWallLine((a + b) / 2), _ => all };
  }

  /// Set by hand also when it is just what it would have been: the slider moves it, or it moves with another.
  static bool _keepsUsual(String name) => kLadderSettings.contains(name) || aboutSetting(name)?.follows != null;

  /// Not as the printer's profile has it, by hand or by the slider.
  bool isChanged(String name) => _setup != null && (offeredFor(name) != null ? _changed.containsKey(name) : setting(name) != defaultFor(name));

  /// Set by hand, so the time slider leaves it alone.
  bool isLocked(String name) => kLadderSettings.contains(name) && _changed.containsKey(name);

  /// Hands a setting back to the time slider.
  void unlock(String name) {
    if (isLocked(name) && _changed.remove(name) != null) _afterChange();
  }

  bool get supportsOn => setting(SettingName.supports) == 'on';

  /// Why [value] cannot be used, or null. The server checks again and knows more; this saves the round trip for the plain cases.
  String? checkSetting(String name, double value) {
    final p = printer;
    String? between(double low, double high, String unit) =>
        value < low || value > high ? 'Choose from ${formatNumber(low)} to ${formatNumber(high)}$unit.' : null;
    if (offeredFor(name) case final offered? when offered.choices == null) {
      final about = aboutSetting(name), unit = about?.unit ?? '';
      if (about?.whole == true && value != value.roundToDouble()) return 'Choose a whole number.';
      if (!offered.takes(value)) return 'Choose from ${formatNumber(offered.low!, decimals: 3)} to ${formatNumber(offered.high!, decimals: 3)}${unit == '%' || unit == '°' ? '' : ' '}$unit.'.replaceFirst(' .', '.');
      final fast = _changed['fan_percent'], slow = _changed['fan_low_percent'];
      if (name == 'fan_low_percent' && fast is num && value > fast) return 'The fan is set to ${formatNumber(fast)}% at most.';
      if (name == 'fan_percent' && slow is num && value < slow) return 'The fan on slow layers is set to ${formatNumber(slow)}%.';
      if (name == 'first_layer_height_mm' && value >= (_thinnestLine(first: true) ?? double.infinity)) return _tooThick(_thinnestLine(first: true)!);
      final layer = setting(name == 'first_layer_line_mm' ? 'first_layer_height_mm' : SettingName.layerHeight);
      if (name.endsWith('_line_mm') && layer is num && value <= layer) return 'A line must be wider than its layer is thick: ${formatNumber(layer)} mm.';
      return null;
    }
    return switch (name) {
      SettingName.nozzle when p != null && value > p.maxNozzleC => "This printer's nozzle can go up to ${formatNumber(p.maxNozzleC)} °C.",
      SettingName.bed when p != null && value > p.maxBedC => "This printer's plate can go up to ${formatNumber(p.maxBedC)} °C.",
      SettingName.bed when value < 0 => 'Choose 0 or more.',
      SettingName.infill => between(0, 100, '%'),
      SettingName.walls => between(1, 10, ''),
      SettingName.nozzle || SettingName.speed || SettingName.layerHeight when value <= 0 => 'Choose more than 0.',
      SettingName.layerHeight when value >= (_thinnestLine() ?? double.infinity) => _tooThick(_thinnestLine()!),
      _ => null,
    };
  }

  static String _tooThick(double line) => 'A layer must be thinner than its lines are wide, and you set those to ${formatNumber(line)} mm.';

  /// Of the line widths set by hand, for the first layer or for the others. The server refuses a layer as thick as that.
  double? _thinnestLine({bool first = false}) {
    final all = [
      for (final MapEntry(:key, :value) in _changed.entries)
        if (key.endsWith('_line_mm') && (key == 'first_layer_line_mm') == first && value is num) value.toDouble(),
    ];
    return all.isEmpty ? null : all.reduce(math.min);
  }

  void setSetting(String name, Object value) {
    setSettings({name: value});
  }

  /// Several at once, as a warning's fix does.
  void setSettings(Map<String, Object> values) {
    final before = Map.of(_changed);
    values.forEach(_put);
    if (!mapEquals(before, _changed)) _afterChange();
  }

  void _put(String name, Object value) {
    if (defaultFor(name) == value && !_keepsUsual(name)) {
      _changed.remove(name);
    } else {
      _changed[name] = value;
    }
  }

  // Settings that are looked at before they are used, as an AI's are.

  /// What [read] gives when [values] are set by hand as well. Nothing is changed.
  T _supposing<T>(Map<String, Object> values, T Function() read) {
    final before = _changed;
    _changed = Map.of(before);
    try {
      values.forEach(_put);
      return read();
    } finally {
      _changed = before;
    }
  }

  /// Why each of [values] cannot be used, all of them taken together. Those that can are not in it.
  Map<String, String> checkSettings(Map<String, Object> values) => _supposing(values, () {
        final known = {for (final about in allSettings) about.name}, most = _setup?.defaults.maxSpeedMmS;
        final out = <String, String>{};
        for (final MapEntry(key: name, :value) in values.entries) {
          final about = aboutSetting(name), offered = offeredFor(name);
          final words = switch (name) {
            SettingName.supports => const ['off', 'on'],
            SettingName.bedGrip => const ['off', 'auto', 'on'],
            _ => [for (final word in about?.words ?? const <SettingWord>[]) if (offered?.choices?.contains(word.value) ?? false) word.value],
          };
          final why = !known.contains(name)
              ? "There is no such setting for this printer."
              : words.isNotEmpty
                  ? (words.contains(value) ? null : 'Choose one of ${words.join(', ')}.')
                  : value is! num
                      ? 'It takes a number.'
                      : name == SettingName.walls && value != value.round()
                          ? 'Choose a whole number.'
                          : name == SettingName.nozzle && value > kHardestNozzleC || name == SettingName.bed && value > kHardestBedC
                              ? 'Nothing may be that hot.'
                              : name == SettingName.speed && most != null && value > most
                                  ? 'This printer can go up to ${formatNumber(most)} mm/s.'
                                  : checkSetting(name, value.toDouble());
          if (why != null) out[name] = why;
        }
        return out;
      });

  /// [values], and with them whatever the time slider would otherwise move because of them: what is tried is then what is printed.
  Map<String, Object> _pinned(Map<String, Object> values) {
    final now = settings, then = _supposing(values, () => settings);
    final moves = kLadderSettings.any((name) => !values.containsKey(name) && now[name] != then[name]);
    return moves ? {for (final name in kLadderSettings) if (now[name] case final value?) name: value, ...values} : values;
  }

  /// Those of [values] that change something. One that is as it is now still counts when it would move along with another of them.
  Map<String, Object> meaningful(Map<String, Object> values) => {
        for (final MapEntry(key: name, :value) in values.entries)
          if (setting(name) != value || _supposing({...values}..remove(name), () => setting(name)) != value) name: value,
      };

  /// The settings that [values] does not name and that move because of them, with what they come to.
  Map<String, Object> movedBy(Map<String, Object> values) => _supposing(_pinned(values), () => {
        for (final about in allSettings)
          if (!values.containsKey(about.name))
            if (setting(about.name) case final then?) about.name: then,
      })
        ..removeWhere((name, then) => setting(name) == then);

  /// What is likely to go wrong with [values].
  List<PrintWarning> warningsWith(Map<String, Object> values, {bool? supportsNeeded}) {
    final all = _pinned(values);
    return _supposing(all, () => _warningsFor(settings, supportsNeeded ?? (setting(SettingName.supports) == 'on' ? null : this.supportsNeeded)));
  }

  /// Slices what is on the plate with [values], which changes nothing on the screen. Throws as [SliceRunner.slice] does. Whoever asks hands it
  /// back with [useTrial] or [dropTrial].
  Future<SliceTrial> trySettings(SliceRun run, Map<String, Object> values) async {
    if (!canSlice) throw SlicerApiException('not_ready', message: "The plate can't be sliced just now.");
    final all = _pinned(values), order = _supposing(all, () => _sliceOf(settings));
    try {
      final result = await _runner.slice(run, printer: order.printer, filament: order.filament, quality: order.quality, settings: order.settings, items: order.items);
      return (values: all, what: order.what, result: result, jobId: run.jobId!, took: run.took);
    } on SlicerApiException catch (e) {
      _runner.forget(run.jobId);
      throw SlicerApiException(e.code, message: _named(e, [for (final item in order.items) item.part]), field: e.field);
    }
  }

  void stopTrial(SliceRun run) => _runner.stop(run);
  void dropTrial(SliceTrial trial) => _runner.forget(trial.jobId);

  /// Sets what was tried, and its slice is the result. False, and nothing is set, when something else has changed since it was tried.
  bool useTrial(SliceTrial trial) {
    if (_disposed || !canEdit || _supposing(trial.values, () => _whatIsShown) != trial.what) return false;
    trial.values.forEach(_put);
    _ahead.keep(_sliceOf(settings), trial.result, trial.jobId, took: trial.took);
    _afterChange();
    return true;
  }

  /// Back to the printer's own. That is where the slider has it, or else it is locked there.
  void resetSetting(String name) {
    if (!_changed.containsKey(name) && !isChanged(name)) return;
    _changed.remove(name);
    if (isChanged(name)) _changed[name] = defaultFor(name)!;
    _afterChange();
  }

  static bool _goesWithFilament(String name) => name == SettingName.nozzle || name == SettingName.bed || aboutSetting(name)?.chosenFor == SettingFor.filament;
  static bool _goesWithQuality(String name) => name == SettingName.speed || name == SettingName.layerHeight || aboutSetting(name)?.chosenFor == SettingFor.quality;

  /// A typed temperature belongs to its filament, and a speed or layer height to its printer and quality: carried over, 260 °C for one
  /// plastic would burn the next. The rest is about the part, and stays. [made] is what they were set for, and [by] what that was then: one of the
  /// user's own may have been changed since.
  void _dropSettingsThatNoLongerFit(_Wanted made, _Setup? by) {
    final now = _setup!;
    bool changed(MyProfile? was, MyProfile? own, [List<String>? only]) {
      if (was == null || own == null || was.id != own.id) return false;
      return was.base != own.base || (only ?? {...was.numbers.keys, ...own.numbers.keys}).any((name) => was.numbers[name] != own.numbers[name]);
    }

    final otherPrinter = made.printer != now.printer.id || changed(by?.printer.own, now.printer.own, const ['nozzle_mm', 'max_speed_mm_s', 'max_acceleration_mm_s2']);
    if (otherPrinter || made.filament != now.filament.id || changed(by?.filament.own, now.filament.own)) {
      _changed.removeWhere((name, _) => _goesWithFilament(name));
    }
    // The printer may be the user's own, and its limits lower than they were.
    if (_changed[SettingName.nozzle] case final num c when c > now.printer.maxNozzleC) _changed.remove(SettingName.nozzle);
    if (_changed[SettingName.bed] case final num c when c > now.printer.maxBedC) _changed.remove(SettingName.bed);
    if (otherPrinter || made.quality != now.quality.id) {
      _changed.removeWhere((name, _) => _goesWithQuality(name));
      _rung = 0;
    }
    bool has(String name) => now.defaults.settings.containsKey(name) || now.defaults.more.containsKey(name);
    for (final name in _elsewhere.keys.where(has).toList()) {
      final value = _elsewhere.remove(name)!;
      _changed.putIfAbsent(name, () => value);
    }
    // Also anything an older or newer app saved that this server does not have.
    final gone = <String>[];
    _changed.removeWhere((name, value) {
      final usual = now.defaults.settings[name], offered = now.defaults.more[name];
      if (usual == null && (offered == null || !offered.takes(value))) {
        gone.add(name);
        if (!has(name) && _staysWithPrint(name)) _elsewhere[name] = value;
        return true;
      }
      return (usual ?? offered!.value) == value && !_keepsUsual(name);
    });
    // Those that wait are said each time: what comes out is not what was asked for.
    _gone = {...gone, ..._elsewhere.keys}.toList();
  }

  /// What is likely to go wrong with what is on the screen, the worst first.
  List<PrintWarning> get warnings => _warningsFor(settings, supportsNeeded);

  List<PrintWarning> _warningsFor(Map<String, Object> settings, bool? supportsNeeded) {
    final setup = _setup;
    if (setup == null) return const [];
    return printWarnings(
      printer: setup.printer,
      filament: setup.filament,
      defaults: _defaultsNow!,
      settings: settings,
      parts: [
        for (final part in parts)
          if (part.placement.foot case final foot) (name: part.name, heightMm: part.topMm, narrowestMm: foot.narrowest, longestMm: math.max(foot.bounds.width, foot.bounds.depth)),
      ],
      supportsNeeded: supportsNeeded,
    );
  }

  // ---------------------------------------------------------------------------------------------- the time slider

  int _rung = 0;
  PrintPriority _priority = PrintPriority.balanced;

  /// What matters most: which settings the slider gives up first.
  PrintPriority get priority => _priority;

  void choosePriority(PrintPriority priority) {
    if (priority == _priority) return;
    _priority = priority;
    _afterChange();
  }

  /// The stops the slider has with what is locked, slowest first. One when there is nothing left to move, none without a printer.
  List<LadderStop> get _stops {
    final setup = _setup;
    if (setup == null) return const [];
    final locked = {for (final e in _changed.entries) if (kLadderSettings.contains(e.key)) e.key: e.value};
    final line = wallLineMm, thinnest = _thinnestLine();
    if (_ladderOf case (final before, final priority, final was, final wide, final thin)? when identical(before, setup) && priority == _priority && wide == line && thin == thinnest && mapEquals(was, locked)) return _ladder;
    _ladderOf = (setup, _priority, locked, line, thinnest);
    final all = printLadder(priority: _priority, nozzleMm: setup.printer.nozzleMm, defaults: setup.defaults.withWallLine(line), locked: locked);
    // Not the ones with layers too thick for a line width set by hand. With none left, what is wrong shows when it is sliced.
    final fit = [for (final stop in all) if (thinnest == null || (stop.settings[SettingName.layerHeight]! as num) < thinnest) stop];
    return _ladder = fit.isEmpty ? all : fit;
  }

  (_Setup, PrintPriority, Map<String, Object>, double, double?)? _ladderOf;
  List<LadderStop> _ladder = const [];

  /// The stop the slider is on: its own rung, or the one that rung has become one with. That is always the next one towards the profile.
  LadderStop? get _stop {
    final all = _stops;
    if (_rung <= 0) return all.where((s) => s.rung >= _rung).firstOrNull ?? all.lastOrNull;
    return all.where((s) => s.rung <= _rung).lastOrNull ?? all.firstOrNull;
  }

  /// Every stop with its time and its worst warning, slowest first.
  List<TimeStop> get timeStops {
    final stops = _stops;
    if (stops.isEmpty) return const [];
    final done = [for (final stop in stops) _ahead[_what(_settingsAt(stop))]?.result];
    final times = stopTimes(stops, {for (final (i, d) in done.indexed) if (d != null) i: d.seconds}, _setup!.defaults);
    return [
      for (final (i, stop) in stops.indexed)
        (
          stop: stop,
          seconds: times[i],
          real: done[i] != null,
          level: _warningsFor(_settingsAt(stop), supportsOn ? null : done[i]?.supportsNeeded ?? supportsNeeded).firstOrNull?.level,
        ),
    ];
  }

  /// Which of [timeStops] the settings are at.
  int get stopIndex => math.max(0, _stops.indexWhere((s) => identical(s, _stop)));

  void chooseStop(LadderStop stop) {
    if (stop.rung == _stop?.rung) return;
    _rung = stop.rung;
    _afterChange();
  }

  /// Moves to the stop nearest to [seconds], and says whether that is near enough. Null when no time is known yet.
  TargetReach? chooseTime(double seconds) {
    final stops = timeStops;
    final found = stopFor(seconds, [for (final s in stops) s.seconds]);
    if (found == null) return null;
    chooseStop(stops[found.index].stop);
    return found.reach;
  }

  /// Whether the server lets us slice stops before anybody asks.
  bool get slicesAhead => _features.contains(kBackgroundFeature);

  /// Whether the time of the stop chosen is being found out just now.
  bool get timing => slicing || _ahead.slicing == _whatIsShown;

  /// Takes over what has been sliced already, and says what should be sliced next. Called at every change of anything.
  void _lookAhead() {
    if (_disposed || _setup == null) return;
    if (slicing || dragging || arranging || saving || (_search?.running ?? false)) return _ahead.hold();
    _showWhatIsDone();
    final ready = stage == SlicerStage.ready && offline == null && _wanted == null && parts.isNotEmpty && !tooMany && !opening && !tipping && !updating && misplaced.isEmpty && !_plate.cancelled;
    if (!slicesAhead || !ready || parts.any((part) => waitsToBeSent(part.model))) return _ahead.want(const []);
    final stops = _stops, at = stopIndex;
    // The one chosen, then its neighbours. A large part takes long: only the one chosen. The first slice tells.
    final order = [for (var i = 0; i < stops.length; i++) i]..sort((a, b) => (a - at).abs() != (b - at).abs() ? (a - at).abs() - (b - at).abs() : b - a);
    // The app's own slicer takes this device's battery and its patience: there, more only on mains power.
    final wanted = (_ahead.big ?? true) || (onDevice && !_mains) ? [settings] : [for (final i in order) _settingsAt(stops[i])];
    _ahead.want([for (final settings in wanted) _sliceOf(settings)]);
  }

  final bool Function() _onMains;
  bool _lastMains = false;
  Stopwatch? _sinceMains;

  /// Asked again after a while only: this is looked at with every change.
  bool get _mains {
    if (_sinceMains == null || _sinceMains!.elapsed > const Duration(seconds: 30)) {
      _lastMains = _onMains();
      _sinceMains = Stopwatch()..start();
    }
    return _lastMains;
  }

  void _showWhatIsDone() {
    for (final plate in _plates) {
      final now = _whatOf(plate), done = _ahead[now];
      if (done == null || plate.jobId == done.jobId) continue;
      plate
        ..result = done.result
        ..resultOf = now
        ..jobId = done.jobId
        ..problem = null;
      if (!supportsOn || done.result.supportsNeeded) plate.knowSupports(done.result.supportsNeeded);
    }
    _ahead.tidy(
      ground: _ground,
      others: {for (final plate in _plates) _groundOf(plate)},
      shown: {for (final plate in _plates) plate.resultOf}.nonNulls.toSet(),
    );
  }

  SliceOf _sliceOf(Map<String, Object> settings) => SliceOf(
        what: _what(settings),
        ground: _ground,
        printer: _setup!.printer.sent,
        filament: _setup!.filament.sent,
        quality: _setup!.quality.id,
        settings: settings,
        // As they stand now: the part may be in the user's hand, and put back again, before the order is sent.
        items: [for (final part in parts) (part: part, rows: part.rows)],
      );

  // ---------------------------------------------------------------------------------------------- parts

  /// Never empty. One with no parts on it is there only while it is shown.
  List<Plate> _plates = [Plate(0)];
  late Plate _plate = _plates.single;
  int _nextPlate = 1;
  int _nextPart = 0;

  List<Plate> get plates => List.unmodifiable(_plates);

  /// The one on the screen. The tools, the settings' times and the buttons are about it alone.
  Plate get plate => _plate;

  /// What is on [plate].
  List<PlatePart> get parts => _plate.parts;
  Iterable<PlatePart> get _allParts => _plates.expand((plate) => plate.parts);
  int get partsInAll => _allParts.length;
  bool get hasParts => _allParts.isNotEmpty;

  /// From 1.
  int numberOf(Plate plate) => _plates.indexOf(plate) + 1;

  /// The server would refuse them all together.
  bool get tooMany => parts.length > kMostOnPlate;

  bool get canChangePlate => !dragging && !tipping && !updating && !arranging && !saving;

  void showPlate(Plate to) {
    if (to == _plate || !canChangePlate || !_plates.contains(to)) return;
    _show(to);
    _tidyPlates();
    _notify();
  }

  void _show(Plate to) {
    _plate = to;
    _selected = null;
    _tool = PartTool.move;
    toolProblem = null;
  }

  /// An empty one, to add parts to. It goes again if it is left empty.
  void addPlate() {
    if (!canChangePlate || !hasParts || parts.isEmpty) return;
    final next = Plate(_nextPlate++);
    _plates = [..._plates, next];
    _show(next);
    _notify();
  }

  /// Drops the empty plates. The one shown gives way to its neighbour only when [leave] it.
  void _tidyPlates({bool leave = false}) {
    final at = _plates.indexOf(_plate);
    final kept = [for (final plate in _plates) if (plate.parts.isNotEmpty || (plate == _plate && !leave)) plate];
    _plates = kept.isEmpty ? [_plate] : kept;
    if (!_plates.contains(_plate)) _show(_plates[math.min(math.max(at, 0), _plates.length - 1)]);
    if (selected == null) _selected = null;
  }

  int _openTurn = 0;
  bool opening = false;

  /// Why the last file could not be opened.
  String? openProblem;

  /// That parts of this print could not be read. Adding a part, which often follows at once, does not take it away.
  String? partsNotice;

  /// Opens a model file and puts it on the plate, in free space, or beside it when there is none. The others stay. [askUnit] is asked when its size looks wrong;
  /// null from it means "leave it". It is not asked when the [unit] is known. False when nothing was opened.
  ///
  /// A STEP, IGES or `.didsa` file is read by the server, whatever slices here, and says its size itself. When it has several solids [askSolids] is
  /// asked which; and [askMissing] when a design needs other files: for those, or an empty list to go on without. Null from either leaves it.
  Future<bool> openFile({
    required String path,
    required String name,
    required String extension,
    required Future<ModelUnit?> Function(LoadedModel model) askUnit,
    ModelUnit? unit,
    ModelPose? pose,
    Future<SolidChoice?> Function(FileSolids found)? askSolids,
    Future<List<PickedModel>?> Function(List<String> missing)? askMissing,
  }) async {
    if (printer == null) return false;
    if (kServerFileKinds[extension] case final kind?) {
      final work = _openOnServer(path, name, kind, pose, askSolids, askMissing);
      _serverWork = work.then((_) {}, onError: (_) {});
      return work;
    }
    final turn = ++_openTurn, plate = _plate.id;
    opening = true;
    openProblem = null;
    _notify();
    LoadedModel? model;
    try {
      if (!kSlicerFileTypes.contains(extension)) throw const FormatException('Choose an STL, OBJ, PLY, glTF or GLB file or, with a DIDSA server, a STEP, IGES or DIDSA file.');
      await MeshViewerPreferences.load(); // how many triangles this device can draw
      Future<LoadedModel> load(ModelUnit unit) async => _loader(
            path: path,
            name: name,
            extension: extension,
            unit: unit,
            folder: await _modelFolder(),
            maxDrawnTriangles: MeshViewerPreferences.maxTriangles,
            pose: pose,
          );
      final first = model = await load(unit ?? usualUnit(extension));
      if (_overtaken(turn, model)) return false;
      if (unit == null && sizeLooksWrong(model.size)) {
        final unit = await askUnit(model);
        if (_overtaken(turn, model)) return false;
        if (unit == null) {
          _discard(model);
          opening = false;
          _notify();
          return false;
        }
        if (unit != model.unit) {
          model = await load(unit);
          _discard(first);
          if (_overtaken(turn, model)) return false;
        }
      }
    } catch (e) {
      if (_disposed || turn != _openTurn) return false;
      opening = false;
      openProblem = "Couldn't open $name. ${e is FormatException ? e.message : e}";
      _notify();
      return false;
    }
    _addNew([(model: model, source: null)], plate);
    return true;
  }

  Completer<void>? _stopOpening;

  /// The last one, down to telling the server to stop.
  Future<void> _serverWork = Future.value();
  bool _asking = false;

  Future<T> _ask<T>(Future<T> answer) async {
    _asking = true;
    try {
      return await answer;
    } finally {
      _asking = false;
    }
  }

  /// What the server is doing for the file that is being opened. Null when nothing can be cancelled.
  String? openingOnServer;

  void cancelOpening() {
    if (_stopUpdate case final stop? when !stop.isCompleted) stop.complete();
    if (_stopOpening == null) return;
    _openTurn++;
    _endOpening();
    opening = false;
    _notify();
  }

  void _endOpening() {
    if (_stopOpening case final stop? when !stop.isCompleted) stop.complete();
    _stopOpening = openingOnServer = null;
  }

  Future<bool> _openOnServer(
    String path,
    String name,
    String kind,
    ModelPose? pose,
    Future<SolidChoice?> Function(FileSolids found)? askSolids,
    Future<List<PickedModel>?> Function(List<String> missing)? askMissing,
  ) async {
    _endOpening();
    final turn = ++_openTurn, plate = _plate.id, stop = _stopOpening = Completer<void>();
    opening = true;
    openProblem = null;
    void say(String what) {
      openingOnServer = what;
      _notify();
    }

    say('Opening $name…');
    bool over() => _disposed || turn != _openTurn;
    final models = <LoadedModel>[];
    String? reading, problem, pieces;
    File? ours;
    FileSolids? found;
    SolidChoice? choice;
    var left = false;
    try {
      await _findFileServer();
      if (over()) return false;
      if (kind == 'didsa') {
        await _refuseLarge(File(path)); // it is all read into memory
        final project = _projectFiles(), files = <String, String>{};
        var design = await gatherDesign(path, name, project: project);
        // One chosen may need others itself, and they may lie in several folders.
        while (!over() && design.missing.isNotEmpty && askMissing != null) {
          final asked = askFirst(design.missing), chosen = await _ask(askMissing(asked));
          if (over()) return false;
          left = chosen == null;
          if (chosen == null || chosen.isEmpty) break;
          files.addAll(tieChosen(asked, [for (final one in chosen) (path: one.path, name: one.name)]));
          design = await gatherDesign(path, name, chosen: files, project: project);
        }
        if (over()) return false;
        if (!left) ours = await File('${(await _ourFolder()).path}${Platform.pathSeparator}design-${_fetched++}.json').writeAsString(design.json);
      }
      if (over()) return false;
      if (!left) {
        final file = ours ?? File(path);
        await _refuseLarge(file);
        say('Sending $name…');
        reading = await _server.addFile(file, kind, abort: stop.future);
        if (over()) return false;
        say('Reading $name on the server…');
        found = await _awaitFile(_server, reading, stop.future, over);
        if (found == null) return false;
        reading = null;
        if (found.solids.isEmpty) throw SlicerApiException(kBadAnswer);
        choice = found.solids.length == 1 && found.missing.isEmpty || askSolids == null
            ? (chosen: [for (final (i, solid) in found.solids.indexed) if (!solid.hidden || found.solids.length == 1) i], placeAs: PlaceAs.apart)
            : await _ask(askSolids(found));
        if (over()) return false;
        left = choice == null || choice.chosen.isEmpty;
      }
      if (!left) {
        final chosen = [for (final i in choice!.chosen) (i, found!.solids[i])];
        final joined = choice.placeAs == PlaceAs.oneObject && chosen.length > 1;
        _refuseMany(chosen.length, joined: joined, fewer: 'Choose fewer');
        // The server has them already: the one that slices, if it is that one, and as long as they stand as they do there.
        final there = identical(_api, _server) && (pose == null || !pose.yUp && !pose.mirrored);
        if (joined) {
          say('Joining ${chosen.length} parts…');
          final whole = await _joined(_server, [for (final (_, solid) in chosen) solid.modelId], _stem(name), stop.future, over, pose: pose);
          if (whole == null) return false;
          models.add(whole.model);
          pieces = whole.pieces;
          if (!there) whole.model.modelId = null;
        } else {
          say('Fetching ${chosen.length == 1 ? 'the part' : '${chosen.length} parts'}…');
          for (final (i, solid) in chosen) {
            final called = found!.solids.length == 1 ? name : (solid.name.isEmpty ? '${_stem(name)} ${i + 1}' : solid.name);
            models.add(await _fetchModel(_server, solid.modelId, called, solid.triangles, pose: pose));
            if (over()) return false;
            if (there) models.last.modelId = solid.modelId;
          }
        }
      }
    } catch (e) {
      problem = switch (e) {
        SlicerApiException(code: 'model_expired') => 'The server has put it away meanwhile. Open the file again.',
        StorageException() => e.message,
        FileSystemException() => "This device couldn't read or write it: ${e.osError?.message ?? e.message}.",
        FormatException() => e.message,
        _ => '$e',
      };
    } finally {
      if (ours != null) unawaited(ours.delete().then((_) {}, onError: (_) {}));
      if (reading != null) await _server.deleteFile(reading).then((_) {}, onError: (_) {});
      if (over() || problem != null) models.forEach(_discard);
      if (!over()) _endOpening();
    }
    if (over()) return false;
    if (problem != null || left) {
      opening = false;
      if (problem != null) openProblem = "Couldn't open $name. $problem";
      _notify();
      return false;
    }
    final notices = [if (found!.leftOut > 0) '$name also has surfaces, or shapes with faults. They can\'t be printed, so they were left out.', if (pieces != null) pieces];
    if (notices.isNotEmpty) partsNotice = notices.join(' ');
    _addNew([for (final model in models) (model: model, source: null)], plate, together: choice!.placeAs == PlaceAs.sideBySide);
    return true;
  }

  static Future<void> _refuseLarge(File file) async {
    if (await file.length() > kMostFileBytes) throw SlicerApiException('too_large', message: 'It is larger than the ${kMostFileBytes ~/ (1024 * 1024)} MB a server takes.');
  }

  void _refuseMany(int solids, {required bool joined, required String fewer}) {
    if (joined && solids > kMostJoined) throw SlicerApiException('too_many', message: 'One object can be made of $kMostJoined parts at most. $fewer.');
    if (partsInAll + (joined ? 1 : solids) > kMostInAll) throw SlicerApiException('too_many', message: 'There can be $kMostInAll parts at most. $fewer, or start a new print.');
  }

  /// One model, called [name], of all the solids that [on] has under [ids], each where it stands. [pieces]: what to say when they do not
  /// all touch. Null when nobody waits for it any more.
  Future<({LoadedModel model, String? pieces})?> _joined(SlicerApi on, List<String> ids, String name, Future<void> stop, bool Function() over, {ModelPose? pose}) {
    final work = _joinOn(on, ids, name, stop, over, pose);
    _beforeLeaving(work);
    return work;
  }

  /// For an object in pieces, where the slicer can be told: whether they stay apart is the user's choice.
  String get _aboutGaps => offeredFor(kClosedGap) == null
      ? ''
      : ' Narrow gaps between them are filled when slicing: "${aboutSetting(kClosedGap)!.label}" in All settings, now ${formatNumber(number(kClosedGap))} mm, says how narrow.';

  /// What must have ended before the connection is closed, or the server goes on working for nobody. All of it ends soon after [dispose].
  final Set<Future<void>> _ending = {};

  void _beforeLeaving(Future<Object?> work) {
    final done = work.then<void>((_) {}, onError: (_) {});
    _ending.add(done);
    unawaited(done.whenComplete(() => _ending.remove(done)));
  }

  Future<({LoadedModel model, String? pieces})?> _joinOn(SlicerApi on, List<String> ids, String name, Future<void> stop, bool Function() over, ModelPose? pose) async {
    final joining = await on.join(ids);
    var ended = false;
    try {
      final made = over() ? null : await _awaitFile(on, joining, stop, over);
      ended = made != null;
      if (made == null) return null;
      if (made.solids.length != 1) throw SlicerApiException(kBadAnswer);
      final whole = made.solids.single, model = await _fetchModel(on, whole.modelId, name, whole.triangles, pose: pose);
      if (over()) {
        _discard(model);
        return null;
      }
      return (
        model: model..modelId = whole.modelId,
        pieces: made.pieces > 1 ? '$name is in ${made.pieces} pieces that do not touch each other. Each has to stand on the plate or on supports.$_aboutGaps' : null,
      );
    } finally {
      if (!ended) _beforeLeaving(on.deleteFile(joining));
    }
  }

  static String _stem(String name) => name.contains('.') ? name.substring(0, name.lastIndexOf('.')) : name;

  /// Whether the server that read the file last can make one object of its solids.
  bool joinsFiles = false;

  /// Throws, in words, when there is no server that reads files.
  Future<void> _findFileServer() async {
    if (!ApiConfig.isConfigured) throw SlicerApiException(kNoServer, message: kFilesNeedServer);
    final Set<String> can;
    try {
      can = await _server.features();
    } on SlicerApiException catch (e) {
      throw SlicerApiException(e.code, message: '$kFilesNeedServer ${e.message}');
    }
    joinsFiles = can.contains(kJoinFeature);
    if (!can.contains(kFilesFeature)) throw SlicerApiException(kNoSlicer, message: 'STEP, IGES and DIDSA files need a newer DIDSA server than this one. Update the server first.');
  }

  /// The server may take minutes, and a phone may lose it for a while. Null when nobody waits for it any more.
  Future<FileSolids?> _awaitFile(SlicerApi on, String id, Future<void> stop, bool Function() over) async {
    final lost = Stopwatch();
    var misses = 0;
    while (true) {
      try {
        final found = await on.file(id);
        if (found != null || over()) return over() ? null : found;
        misses = 0;
        lost
          ..stop()
          ..reset();
      } on SlicerApiException catch (e) {
        if (over()) return null;
        // Time also passes while the system has the app asleep, asking nothing.
        if (e.code != kNoAnswer || lost.elapsed > _patience && ++misses > 8) rethrow;
        lost.start();
      }
      await Future.any([Future<void>.delayed(_pollEvery), stop]);
      if (over()) return null;
    }
  }

  /// Puts new parts on the plate that was shown when they were asked for, as one undo step: each in free space, the largest first, or [together], side by side as they are in
  /// their own numbers.
  void _addNew(List<({LoadedModel model, DesignSource? source})> found, int plate, {bool together = false}) {
    _models.addAll([for (final one in found) one.model]);
    opening = false;
    // An arrangement still being worked out is of the plate without these parts.
    cancelArrange();
    endDrag();
    _selected = null; // the settings and Slice come back
    _tool = PartTool.move;
    _change(() {
      // Another plate may be shown by now, and an empty one goes when it is left.
      if (_plate.id != plate) {
        if (!_plates.any((p) => p.id == plate)) _plates = [..._plates, Plate(plate)];
        _show(_plates.firstWhere((p) => p.id == plate));
      }
      final centre = _rules!.bounds.centre, names = _names, standing = [for (final part in parts) part.placement];
      final places = <int, Placement>{};
      if (together && found.length > 1) {
        final group = _boxRound([for (final one in found) one.model.foot]);
        final spot = _spotFor(Placement(tilt: kUpright, foot: group, x: centre.x, y: centre.y), standing);
        final (c, s) = cosSin(spot.turn);
        for (final (i, one) in found.indexed) {
          final foot = one.model.foot, dx = foot.middle.x - group.middle.x, dy = foot.middle.y - group.middle.y;
          places[i] = Placement(tilt: kUpright, foot: foot, x: spot.x + c * dx - s * dy, y: spot.y + s * dx + c * dy, turn: spot.turn);
        }
      } else {
        double size(int i) => found[i].model.size.x * found[i].model.size.y;
        for (final i in [for (var i = 0; i < found.length; i++) i]..sort((a, b) => size(b).compareTo(size(a)))) {
          final at = places[i] = _spotFor(Placement(tilt: kUpright, foot: found[i].model.foot, x: centre.x, y: centre.y), standing);
          standing.add(at);
        }
      }
      _plate.parts = [
        ...parts,
        for (final (i, one) in found.indexed)
          () {
            final name = freshName(one.model.name, names);
            names.add(name);
            return PlatePart(id: _nextPart++, model: one.model, source: one.source, placement: places[i]!, name: name);
          }(),
      ];
    });
  }

  /// The ground of a box that holds them all.
  static Footprint _boxRound(List<Footprint> feet) {
    var minX = double.infinity, minY = double.infinity, maxX = double.negativeInfinity, maxY = double.negativeInfinity, high = 0.0;
    for (final foot in feet) {
      for (final p in foot.outline) {
        minX = math.min(minX, p.x + foot.middle.x);
        minY = math.min(minY, p.y + foot.middle.y);
        maxX = math.max(maxX, p.x + foot.middle.x);
        maxY = math.max(maxY, p.y + foot.middle.y);
      }
      high = math.max(high, foot.height);
    }
    final x = (maxX - minX) / 2, y = (maxY - minY) / 2;
    return Footprint(outline: [(x: -x, y: -y), (x: x, y: -y), (x: x, y: y), (x: -x, y: y)], middle: (x: (minX + maxX) / 2, y: (minY + maxY) / 2), low: 0, high: high);
  }

  Set<String> get _names => {for (final part in _allParts) part.name};

  /// Where a part that comes to a plate goes.
  Placement _spotFor(Placement at, List<Placement> others) {
    if (others.isEmpty) return at;
    return _free(at, others) ?? besidePlate(_rules!, at, others);
  }

  /// The nearest place to [at] that is free, with a little room round it if there is any.
  Placement? _free(Placement at, List<Placement> others) {
    final rules = _rules!;
    if (others.isEmpty) return rules.nearestFit(at);
    if (FreeSpace(rules, taken: others).nearest(at) case final found?) return found;
    final near = rules.nearestFit(at);
    if (near != null && !others.any(near.overlaps)) return near;
    return FreeSpace(rules, taken: others, gapMm: 0, cell: 0.5).nearest(at);
  }

  void dropOpenProblem() {
    openProblem = null;
    _notify();
  }

  void dropPartsNotice() {
    partsNotice = null;
    _notify();
  }

  bool _overtaken(int turn, LoadedModel model) {
    if (!_disposed && turn == _openTurn) return false;
    _discard(model);
    return true;
  }

  /// Every model whose file is still there: also of parts that only undo would bring back.
  final Set<LoadedModel> _models = {};

  void _discardUnused() {
    final used = {
      for (final part in _allParts) part.model,
      for (final step in [..._undo, ..._redo]) ...step.layout.models,
    };
    for (final model in _models.difference(used)) {
      _models.remove(model);
      // The saved plate may still name it, until the next one is written.
      prints == null ? _discard(model) : _unneeded.add(model.stl);
    }
  }

  void _discard(LoadedModel model) => unawaited(model.stl.delete().then((_) {}, onError: (_) {}));

  Future<Directory> _ourFolder() => _folder ??= _temporaryFolder().then((folder) async {
        await clearOldSlicerFiles(folder, DateTime.now());
        return folder.createTemp(kSlicerFolder);
      });

  // ---------------------------------------------------------------------------------------------- moving and turning

  PlateRules? _rules;
  int? _selected;
  PartTool _tool = PartTool.move;

  /// The part the tools work on.
  PlatePart? get selected => parts.where((p) => p.id == _selected).firstOrNull;
  PartTool get tool => _tool;

  /// Null leaves the part's tools.
  void select(PlatePart? part) {
    if (part?.id == _selected || (part != null && !parts.contains(part))) return;
    endDrag(keep: false);
    _selected = part?.id;
    _tool = PartTool.move;
    toolProblem = null;
    _notify();
  }

  void chooseTool(PartTool tool) {
    _tool = tool;
    toolProblem = null;
    _notify();
  }

  /// Why the last tap on a face did nothing.
  String? toolProblem;

  /// Each step holds how things were before it.
  final List<Step> _undo = [], _redo = [];
  static const int _mostSteps = 200;

  /// The part being dragged, and where everything stood before.
  ({PlatePart part, Placement from, Layout before})? _dragged;

  /// True while a large part's new footprint is being worked out.
  bool tipping = false;
  int _tipTurn = 0;

  bool get dragging => _dragged != null;

  /// Nothing else is going on, so what is on the plates can be changed.
  bool get canEdit => !dragging && !tipping && !updating && !arranging && _rules != null;
  bool get canMove => selected != null && canEdit;
  bool get canUndo => _undo.isNotEmpty && canEdit;
  bool get canRedo => _redo.isNotEmpty && canEdit;

  Layout get _layout => Layout.of(_plates.where((plate) => plate.parts.isNotEmpty));

  void undo() {
    if (canUndo) _step(_undo, _redo);
  }

  void redo() {
    if (canRedo) _step(_redo, _undo);
  }

  void _step(List<Step> from, List<Step> to) {
    final step = from.removeLast();
    to.add((layout: _layout, supports: step.supports == null ? null : setting(SettingName.supports), before: step.after, after: step.before));
    _plates = step.layout.restore();
    _fixes.clear();
    if (_plates.isEmpty) _plates = [Plate(_nextPlate++)];
    final back = _plates.where((plate) => plate.id == step.before).firstOrNull ?? _plates.last;
    if (back != _plate) _show(back);
    if (selected == null) _selected = null;
    for (final plate in _plates) {
      // While it was away the server was told to drop its file.
      if (plate.resultOf case final what? when _ahead[what]?.jobId != plate.jobId) plate.dropResult();
    }
    if (step.supports case final supports?) _put(SettingName.supports, supports);
    toolProblem = null;
    _afterChange();
  }

  void _remember(Layout before, int shown, {Object? supports}) {
    _undo.add((layout: before, supports: supports, before: shown, after: _plate.id));
    final drop = _undo.length > _mostSteps || _redo.isNotEmpty;
    if (_undo.length > _mostSteps) _undo.removeAt(0);
    _redo.clear();
    if (drop) _discardUnused();
  }

  /// Everything that [change] does to the parts and the plates is one undo step; nothing done is none. [supports] is what that setting was,
  /// if it changed too.
  void _change(void Function() change, {Object? supports}) {
    toolProblem = null;
    final before = _layout, shown = _plate.id;
    change();
    _fixes.clear();
    _tidyPlates(leave: true);
    if (supports == null && before.sameAs(_layout)) return _notify();
    _remember(before, shown, supports: supports);
    _afterChange();
  }

  /// One undo step. The copies linked to the part take its size and way up.
  void _place(PlatePart part, Placement to) => _change(() => _set(part, to));

  /// [turn] is what the copies are turned to, if not by as much as the part.
  void _set(PlatePart part, Placement to, {double Function(double turn)? turn}) {
    final from = part.placement;
    if (!identical(from.foot, to.foot)) {
      for (final copy in linkedTo(part)) {
        copy.placement = copy.placement.shapedAs(to, turn: turn?.call(copy.placement.turn) ?? copy.placement.turn + to.turn - from.turn);
      }
    }
    part.placement = to;
  }

  /// The other copies that stay the same size and the same way up as [part], on every plate.
  List<PlatePart> linkedTo(PlatePart part) => [for (final other in _allParts) if (other.link == part.link && other != part) other];

  /// The part may be put a little off the plate, and is shown in red there, but not out of sight.
  Placement _inReach(Placement at) {
    final b = _rules!.bounds;
    // As far as a part waits beside the plate.
    final x = math.max(b.width / 2, at.bounds.width / 2 + 10), y = math.max(b.depth / 2, at.bounds.depth / 2 + 10);
    return at.movedTo(at.x.clamp(b.minX - x, b.maxX + x), at.y.clamp(b.minY - y, b.maxY + y));
  }

  void moveTo({double? x, double? y}) {
    final part = selected;
    if (part == null || !canMove) return;
    _place(part, _inReach(part.placement.movedTo(x ?? part.placement.x, y ?? part.placement.y)));
  }

  void centre() => moveTo(x: _rules?.bounds.centre.x, y: _rules?.bounds.centre.y);

  void turnTo(double degrees) {
    final part = selected;
    if (part != null && canMove) _place(part, part.placement.turnedTo(degrees));
  }

  void turnBy(double degrees) => turnTo((selected?.placement.turn ?? 0) + degrees);

  /// A drag is one undo step, however many places it passes. Until [endDrag] nothing is remembered, and a running slice goes on: a pinch
  /// can begin as a drag, and is then put back.
  void beginDrag(PlatePart part) {
    if (!canEdit || !parts.contains(part)) return;
    _dragged = (part: part, from: part.placement, before: _layout);
  }

  /// Ignored when the drag was ended by something else: another printer, or another part opened.
  void dragTo(Placement to) {
    final part = _dragged?.part;
    if (part == null) return;
    final next = _inReach(to);
    if (part.placement.sameAs(next)) return;
    part.placement = next;
    toolProblem = null;
    _check(rough: part.model.mesh.triangleCount > kLightTriangles);
    _notify();
  }

  void endDrag({bool keep = true}) {
    final drag = _dragged;
    if (drag == null) return;
    _dragged = null;
    if (keep && !drag.part.placement.sameAs(drag.from)) {
      _remember(drag.before, _plate.id);
      return _afterChange();
    }
    // Put back: nothing changed, so a running slice goes on, and what the last one said still stands.
    drag.part.placement = drag.from;
    _check();
    _notify();
  }

  /// A quarter turn onto another side.
  Future<void> tip(TipWay way) => _tipTo((part) async => _tippedOver(part, way));

  FutureOr<Placement> _tippedOver(PlatePart part, TipWay way) {
    final tilt = tippedOver(part.placement, way);
    final foot = part.model.footprint(tilt, like: part.placement);
    return foot is Future<Footprint> ? foot.then((f) => part.placement.tipped(tilt, f)) : part.placement.tipped(tilt, foot);
  }

  /// Puts the face that a ray meets on the plate. The ray is in plate millimetres. [toolProblem] says why when it cannot.
  Future<void> layOnFace(vm.Ray ray) async {
    final done = await _tipTo((part) async {
      final toModel = part.matrix.clone()..invert();
      final laid = await part.model.laidOn(part.placement, toModel.transformed3(ray.origin), toModel.rotated3(ray.direction));
      if (laid.problem case final problem?) return problem.words;
      // Already on that face: nothing to undo.
      return listEquals(laid.tilt, part.placement.tilt) ? part.placement : part.placement.tipped(laid.tilt!, laid.foot!);
    });
    // One tap, one face: the next tap should not tip it again.
    if (done && _tool == PartTool.layFlat) chooseTool(PartTool.move);
  }

  /// [work] gives the new placement, or words that say why there is none. It must read the part's place after any waiting, since another
  /// printer chosen meanwhile moves the part. False when nothing came of it.
  Future<bool> _tipTo(Future<Object> Function(PlatePart part) work) async {
    final part = selected;
    if (part == null || !canMove) return false;
    final turn = ++_tipTurn;
    tipping = true;
    toolProblem = null;
    _notify();
    Object done;
    try {
      done = await work(part);
    } catch (error) {
      done = "Couldn't read the part again: $error";
    }
    if (_disposed || turn != _tipTurn) return false;
    tipping = false;
    if (done is! Placement) {
      toolProblem = '$done';
      _notify();
      return false;
    }
    _place(part, done);
    return true;
  }

  // ---------------------------------------------------------------------------------------------- size, and what a part is

  /// 1 is as its file has it.
  Future<void> resizeTo(double scale) async {
    final part = selected;
    if (part == null || !canMove || !(scale >= kSmallestScale && scale <= kLargestScale) || scale == part.placement.scale) return;
    final sized = part.placement.sizedTo(scale), box = sized.foot.bounds;
    if (!sized.foot.ground.isCoarse(math.max(box.width, box.depth))) return _place(part, sized);
    // A detailed part made much larger: its outline is worked out again, or it would seem to touch what it does not.
    await _tipTo((part) async {
      final foot = await part.model.footprint(sized.tilt, like: sized);
      return part.placement.sizedTo(scale).tipped(sized.tilt, foot);
    });
  }

  /// Left and right swapped, as seen from the front. Each copy where it stands.
  void mirror() {
    final part = selected;
    if (part != null && canMove) _change(() => _set(part, part.placement.inMirror(), turn: (turn) => -turn));
  }

  /// As large as fits this printer, and somewhere free if it can be.
  void shrinkToPlate(PlatePart part) {
    if (!canEdit || !parts.contains(part)) return;
    select(part);
    final by = shrinkToFit(_rules!, part.placement);
    if (by == null) {
      toolProblem = '${part.name} cannot be made to fit this printer.';
      return _notify();
    }
    final sized = part.placement.sizedTo(part.placement.scale * by);
    _place(part, _free(sized, _othersOf(part)) ?? _rules!.nearestFit(sized) ?? sized);
  }

  void rename(PlatePart part, String name) {
    final tidy = name.trim();
    if (tidy.isNotEmpty && canEdit && _allParts.contains(part)) _change(() => part.name = tidy);
  }

  /// Whether Arrange must leave the part where it is.
  void keepHere(PlatePart part, bool keep) {
    if (canEdit && _allParts.contains(part)) _change(() => part.kept = keep);
  }

  /// Its copies no longer follow it, nor it them.
  void makeSeparate(PlatePart part) {
    if (canEdit && linkedTo(part).isNotEmpty) _change(() => part.link = _nextPart++);
  }

  void remove(PlatePart part) {
    if (!canEdit || !_allParts.contains(part)) return;
    _change(() {
      for (final plate in _plates) {
        plate.parts = [for (final p in plate.parts) if (p != part) p];
      }
    });
  }

  /// To another plate, or to a new one, which is then shown.
  void moveToPlate(PlatePart part, Plate? to) {
    if (!canEdit || saving || !parts.contains(part) || to == _plate) return;
    _change(() {
      _plate.parts = [for (final p in parts) if (p != part) p];
      final target = to ?? Plate(_nextPlate++);
      if (to == null) _plates = [..._plates, target];
      final middle = _rules!.fits(part.placement) ? part.placement : part.placement.movedTo(_rules!.bounds.centre.x, _rules!.bounds.centre.y);
      part.placement = _spotFor(middle, [for (final p in target.parts) p.placement]);
      target.parts = [...target.parts, part];
      _show(target);
    });
  }

  // ---------------------------------------------------------------------------------------------- copies

  CopyChoice copyChoice = (way: CopyWay.number, count: 1, across: 2, back: 2, gap: kUsualGapMm);

  void chooseCopies({CopyWay? way, int? count, int? across, int? back, double? gap}) {
    final now = copyChoice;
    copyChoice = (
      way: way ?? now.way,
      count: (count ?? now.count).clamp(1, kMostInAll - 1),
      across: (across ?? now.across).clamp(1, kMostOnPlate),
      back: (back ?? now.back).clamp(1, kMostOnPlate),
      gap: (gap ?? now.gap).clamp(0, 100),
    );
    _notify();
  }

  (CopyChoice, PlateRules, PlatePart, int, bool, Object)? _planOf;
  CopiesPlan? _plan;

  /// The copies as they would be, while that tool is open: ghosts until [addCopies].
  CopiesPlan? get copiesPlan {
    final part = selected, rules = _rules;
    if (part == null || rules == null || _tool != PartTool.copies || !canEdit) return null;
    final choice = copyChoice, standing = [for (final p in parts) p.placement];
    if (_planOf case (final was, final before, final of, final many, final wasKept, final List<Placement> stood)?
        when was == choice && before == rules && of == part && many == partsInAll && wasKept == part.kept && listEquals(stood, standing)) {
      return _plan;
    }
    _planOf = (choice, rules, part, partsInAll, part.kept, standing);
    final others = _othersOf(part), at = part.placement, left = math.max(0, kMostInAll - partsInAll);
    return _plan = switch (choice.way) {
      CopyWay.number => planNumber(rules, at, others, math.min(choice.count, left), canMove: !part.kept),
      CopyWay.grid => planGrid(rules, at, others, across: choice.across, back: choice.back, gap: choice.gap, left: left, canMove: !part.kept),
      CopyWay.fill => planFill(rules, at, others, left: left, canMove: !part.kept),
    };
  }

  /// Makes the copies that fit, and more plates for those that go elsewhere. One undo step.
  void addCopies() {
    final part = selected, plan = copiesPlan;
    if (part == null || plan == null || plan.adds == 0) return;
    _change(() {
      final names = _names;
      PlatePart copy(Placement at) {
        final name = freshName(part.name, names);
        names.add(name);
        return PlatePart(id: _nextPart++, model: part.model, source: part.source, placement: at, name: name, link: part.link);
      }

      part.placement = plan.original ?? part.placement;
      _plate.parts = [...parts, for (final ghost in plan.ghosts) if (ghost.fits) copy(ghost.at)];
      var left = plan.elsewhere;
      while (left > 0) {
        final spots = fillEmpty(_rules!, part.placement, math.min(left, kMostOnPlate));
        if (spots.isEmpty) break;
        // Every full plate is the same.
        do {
          _plates = [..._plates, Plate(_nextPlate++)..parts = [for (final at in spots) copy(at)]];
          left -= spots.length;
        } while (left >= spots.length);
      }
      _tool = PartTool.move;
    });
  }

  // ---------------------------------------------------------------------------------------------- arranging

  SliceRun? _arranging;
  bool get arranging => _arranging != null;

  bool get offersArrange => onDevice || _features.contains(kSendFeature);
  bool get canArrange => offersArrange && stage == SlicerStage.ready && _wanted == null && parts.isNotEmpty && canEdit && !slicing && !opening && !saving;

  void cancelArrange() {
    final run = _arranging;
    if (run == null) return;
    _arranging = null;
    _runner.stop(run);
    _notify();
  }

  /// The server, or without one the app, finds room for the parts of this plate, or of [all] of them, on as many plates as they need. Kept parts stay. One undo step.
  Future<void> arrange({bool all = false}) async {
    if (!canArrange) return;
    bool keeps(Plate plate) => plate.parts.any((part) => part.kept);
    // The server keeps parts on one plate only. Any other plate with kept parts is left as it is.
    final first = !all || keeps(_plate) ? _plate : _plates.where(keeps).firstOrNull ?? _plates.first;
    final sheets = [first, if (all) for (final plate in _plates) if (plate != first && !keeps(plate)) plate];
    final from = [for (final sheet in sheets) ...sheet.parts];
    final kept = [for (final part in from) if (part.kept) part];
    String? wrong;
    if (from.length > kMostInAll) wrong = 'No more than $kMostInAll parts can be arranged at once. Arrange one plate at a time.';
    for (final part in kept) {
      final other = part.overlapping.where((p) => p.kept).firstOrNull;
      if (other != null) wrong ??= '${part.name} and ${other.name} overlap, and both are kept where they are. Move one, or turn Keep here off.';
      if (part.problem case final problem? when problem != PlateProblem.overlap) wrong ??= '${part.name} is kept where it is, and ${problem.words}';
    }
    toolProblem = wrong;
    if (wrong != null) return _notify();

    if (onDevice) return _arrangeHere(sheets, from);

    final run = _arranging = SliceRun();
    final printer = _setup!.printer.sent;
    _notify();
    List<({int plate, List<double> matrix})> answers;
    try {
      answers = await _runner.withModels(
        run,
        {for (final part in from) part.model},
        () => api.arrange(printer: printer, gapMm: kUsualGapMm, items: [
          for (final part in from) (item: SliceItem(modelId: part.model.modelId!, matrix: part.rows), keep: part.kept),
        ]),
      );
      if (answers.length != from.length) throw SlicerApiException(kBadAnswer);
    } on SliceStopped {
      return;
    } on SlicerApiException catch (e) {
      if (_disposed || !identical(_arranging, run)) return;
      _arranging = null;
      toolProblem = _named(e, from);
      return _notify();
    }
    if (_disposed || !identical(_arranging, run)) return;
    _arranging = null;
    // Another printer has come meanwhile: these places are for the old one.
    if (!_sameSent(_setup?.printer.sent, printer)) return _notify();
    _setDown(sheets, from, [for (final a in answers) a.plate], (i) => from[i].placement.setDown(answers[i].matrix));
  }

  /// Each of the parts goes to the sheet with its number, to the place [at] gives for it; kept ones stay. One undo step.
  void _setDown(List<Plate> sheets, List<PlatePart> from, List<int> sheetOf, Placement Function(int i) at) => _change(() {
        final sheetsNow = [...sheets, for (var i = sheets.length; i <= sheetOf.fold(0, math.max); i++) Plate(_nextPlate++)];
        for (final (number, sheet) in sheetsNow.indexed) {
          sheet.parts = [for (final (i, part) in from.indexed) if (sheetOf[i] == number) part];
          if (!_plates.contains(sheet)) _plates = [..._plates, sheet];
        }
        for (final (i, part) in from.indexed) {
          if (!part.kept) part.placement = at(i);
        }
      });

  /// The same without a server: the largest first, each as near to the middle as there is room, on the next plate when there is none. It
  /// takes a little more room than the server does.
  Future<void> _arrangeHere(List<Plate> sheets, List<PlatePart> from) async {
    final run = _arranging = SliceRun(), rules = _rules!, centre = rules.bounds.centre;
    _notify();
    double ground(PlatePart part) => part.placement.bounds.width * part.placement.bounds.depth;
    final order = [for (final part in from) if (!part.kept) part]..sort((a, b) => ground(b).compareTo(ground(a)));
    final kept = [for (final part in from) if (part.kept) part];
    final places = <PlatePart, (int, Placement)>{for (final part in kept) part: (0, part.placement)};
    final spaces = <FreeSpace>[];
    // How many parts each sheet has: the slicer takes only so many on one plate.
    final count = <int>[kept.length];
    // A copy finds no room where the one before it found none.
    final full = <(Footprint, double), int>{};
    for (final part in order) {
      // The screen goes on, and so does Cancel.
      await Future<void>.delayed(Duration.zero);
      if (_disposed || !identical(_arranging, run)) return;
      if (!identical(_rules, rules)) {
        // Another printer has come meanwhile.
        _arranging = null;
        return _notify();
      }
      final at = part.placement, key = (at.foot, at.turn), alone = at.movedTo(centre.x, centre.y);
      for (var i = full[key] ?? 0;; i++) {
        final isNew = i == spaces.length;
        if (isNew) {
          spaces.add(FreeSpace(rules, taken: [if (i == 0) for (final part in kept) part.placement]));
          if (i > 0) count.add(0);
        }
        Placement? place = count[i] < kMostOnPlate ? spaces[i].nearest(alone) : null;
        // One that only just fits by itself is not found with room round it.
        if (place == null && count[i] == 0) {
          place = rules.nearestFit(alone);
          if (place == null) {
            _arranging = null;
            toolProblem = '${part.name} does not fit on the plate. Nothing was moved.';
            return _notify();
          }
          spaces[i].add(place);
        }
        if (place == null) continue;
        places[part] = (i, place);
        count[i]++;
        full[key] = i;
        break;
      }
    }
    _arranging = null;
    _setDown(sheets, from, [for (final part in from) places[part]!.$1], (i) => places[from[i]]!.$2);
  }

  /// Ids, or all of what is the user's own.
  static bool _sameSent(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);

  /// What the server says is wrong, with the part's name: it only knows their numbers.
  String _named(SlicerApiException e, List<PlatePart> parts) {
    final at = int.tryParse(RegExp(r'^items\[(\d+)\]').firstMatch(e.field ?? '')?.group(1) ?? '');
    final part = at == null || parts.length < 2 ? null : parts.elementAtOrNull(at);
    if (part == null) return e.message;
    if (e.code != 'overlap') return '${part.name}: ${e.message}';
    final numbers = [for (final m in RegExp(r'part (\d+)', caseSensitive: false).allMatches(e.message)) int.parse(m.group(1)!) - 1];
    final other = numbers.where((n) => n != at).map(parts.elementAtOrNull).nonNulls.firstOrNull;
    return '${part.name} overlaps ${other?.name ?? 'another part'}. Move them apart.';
  }

  // ---------------------------------------------------------------------------------------------- what does not fit

  List<Placement> _othersOf(PlatePart part) => [
        for (final plate in _plates)
          if (plate.parts.contains(part))
            for (final other in plate.parts)
              if (other != part) other.placement,
      ];

  /// The parts of this plate that do not fit where they stand. Slice waits until there are none.
  List<PlatePart> get misplaced => misplacedOn(_plate);
  List<PlatePart> misplacedOn(Plate plate) => [
        for (final part in plate.parts)
          if (part.problem != null) part,
      ];

  /// [rough]: while a very large part is dragged, only by its outline.
  void _check({bool rough = false}) {
    final rules = _rules;
    if (rules == null) return;
    for (final part in _allParts) {
      final now = (part.placement, rules, rough);
      if (_checked[part.id]?.$1 != now) {
        _checked[part.id] = (now, rules.problem(part.placement, rough ? null : part.model.mesh.positions));
        _fixes.clear();
      }
      part.overlapping = const [];
    }
    final before = Map.of(_pairs);
    _pairs.clear();
    for (final plate in _plates) {
      for (final (i, a) in plate.parts.indexed) {
        for (final b in plate.parts.skip(i + 1)) {
          final p = a.placement, q = b.placement, one = p.bounds, two = q.bounds;
          if (one.minX >= two.maxX || two.minX >= one.maxX || one.minY >= two.maxY || two.minY >= one.maxY) continue;
          final known = before[(a.id, b.id)];
          final now = known != null && identical(known.$1, p) && identical(known.$2, q) ? known : (p, q, p.overlaps(q));
          _pairs[(a.id, b.id)] = now;
          if (!now.$3) continue;
          a.overlapping = [...a.overlapping, b];
          b.overlapping = [...b.overlapping, a];
        }
      }
    }
    for (final part in _allParts) {
      part.problem = _checked[part.id]!.$2 ?? (part.overlapping.isEmpty ? null : PlateProblem.overlap);
    }
  }

  /// What each part was last checked as, and what came of it: a setting changed is no reason to go through its triangles again.
  final Map<int, ((Placement, PlateRules, bool), PlateProblem?)> _checked = {};

  /// The pairs near enough to overlap, by their ids, and whether they do.
  final Map<(int, int), (Placement, Placement, bool)> _pairs = {};
  final Map<int, Object?> _fixes = {};

  /// The one that Fix moves: of two that overlap, not the one to be kept.
  PlatePart _toMove(PlatePart part) =>
      part.problem == PlateProblem.overlap && part.kept ? part.overlapping.where((p) => !p.kept).firstOrNull ?? part : part;

  /// Where [_toMove] would fit, or the ways to tip the part that make it low enough, or null. Worked out once, when first asked for.
  Object? _fixFor(PlatePart part) => _fixes.putIfAbsent(part.id, () {
        final rules = _rules!, moved = _toMove(part), at = part.placement;
        if (part.problem != PlateProblem.tooTall) return _free(moved.placement, _othersOf(moved));
        final ways = TipWay.values.where((way) => heightTipped(at, way) <= rules.printer.heightMm).toList();
        return ways.isEmpty ? null : ways;
      });

  /// Whether the part would fit on this printer if nothing else stood on the plate, turned if need be.
  bool fitsAlone(PlatePart part) {
    final at = part.placement, rules = _rules!;
    if (_alone[part.id] case (final was, final before, final fits)? when identical(was, at) && identical(before, rules)) return fits;
    final fits = at.foot.height <= rules.printer.heightMm && rules.nearestFit(at) != null;
    _alone[part.id] = (at, rules, fits);
    return fits;
  }

  final Map<int, (Placement, PlateRules, bool)> _alone = {};

  bool canFix(PlatePart part) => part.problem != null && canEdit && _fixFor(part) != null;

  /// Moves the part to the nearest place where it fits and nothing else stands, turned if it has to be, or tips it over when it is too tall.
  /// One undo step.
  Future<void> fix(PlatePart part) async {
    if (!canFix(part)) return;
    final how = _fixFor(part), moved = _toMove(part);
    select(moved);
    if (how is Placement) return _place(moved, how);
    await _tipTo((part) async {
      Placement? first; // only which way up: its place may be out of date after the next wait
      for (final way in how as List<TipWay>) {
        final tipped = await _tippedOver(part, way);
        first ??= tipped;
        final others = _othersOf(part);
        if (_rules!.problem(tipped, part.model.mesh.positions) == null && !others.any(tipped.overlaps)) return tipped;
        if (_free(tipped, others) case final fits?) return fits;
      }
      return part.placement.tipped(first!.tilt, first.foot);
    });
  }

  // ---------------------------------------------------------------------------------------------- slicing

  SlicePhase phase = SlicePhase.idle;
  SliceRun? _run;

  /// The plate being sliced, which need not be the one shown: one slice at a time from one app.
  Plate? _slicingPlate;
  String? _slicingWhat;

  Plate? get slicingPlate => slicing ? _slicingPlate : null;

  SliceResult? get result => parts.isEmpty ? null : _plate.result;

  /// Why the last slice or save did not work. Goes when anything is changed.
  SlicerApiException? get sliceProblem => _plate.problem;

  /// Whether the part needs supports, as far as the last slice without them could tell. Null: not known.
  bool? get supportsNeeded => _plate.supportsNeeded;

  bool get slicing => phase != SlicePhase.idle;
  bool get canSlice => stage == SlicerStage.ready && offline == null && _wanted == null && parts.isNotEmpty && !tooMany && !slicing && !opening && canEdit && misplaced.isEmpty;

  /// The result is of something else than what is on the screen now.
  bool get outOfDate => outOfDateOn(_plate);
  bool outOfDateOn(Plate plate) => plate.result != null && plate.resultOf != _whatOf(plate);
  bool get canSave => result != null && !outOfDate && _wanted == null && !opening && !saving;

  /// Everything the finished file depends on.
  String get _whatIsShown => _what(settings);
  String _what(Map<String, Object> settings, {Plate? on}) => '${_groundOf(on ?? _plate)} ${_written(settings, ladder: true)}';
  String _whatOf(Plate plate) => _what(settings, on: plate);

  /// The same but for the settings the time slider moves.
  String get _ground => _groundOf(_plate);
  String _groundOf(Plate plate) => jsonEncode([
        // All of the user's own: a file made before it was put right is not of what is chosen now.
        _setup?.printer.sent,
        _setup?.filament.sent,
        _setup?.quality.id,
        _written(settings, ladder: false),
        for (final part in plate.parts) [part.id, part.model.serial, part.placement.written],
      ]);

  /// 15 and 15.0 are the same.
  String _written(Map<String, Object> settings, {required bool ladder}) => jsonEncode([
        for (final name in settings.keys.toList()..sort())
          if (kLadderSettings.contains(name) == ladder) [name, switch (settings[name]) { final num n => n.toDouble(), final other => other }],
      ]);

  Future<void> slice() async {
    if (!canSlice) return;
    final order = _sliceOf(settings), plate = _plate..cancelled = false;
    // It may be on its way already, for the slider: then it is only hurried.
    final ahead = _ahead.take(order.what);
    final run = _run = ahead?.run ?? SliceRun();
    void follow(SlicePhase now) {
      if (run.stopped) return;
      phase = now;
      _notify();
    }

    _slicingWhat = order.what;
    _slicingPlate = plate
      ..dropResult()
      ..problem = null;
    phase = SlicePhase.sending;
    ahead == null ? run.onPhase = follow : run.hurry(follow);
    _notify();
    try {
      final done = await (ahead?.result ??
          _runner.slice(run, printer: order.printer, filament: order.filament, quality: order.quality, settings: order.settings, items: order.items));
      if (run.stopped) return;
      _ahead.keep(order, done, run.jobId!, took: run.took);
    } on SliceStopped {
      return;
    } on SlicerApiException catch (e) {
      if (run.stopped) return;
      plate
        ..problem = SlicerApiException(e.code, message: _named(e, [for (final item in order.items) item.part]), field: e.field)
        ..cancelled = true;
      // It may still be running, if it was the connection that failed.
      _runner.forget(run.jobId);
    }
    phase = SlicePhase.idle;
    _notify();
  }

  /// Stops a slice, here and on the server.
  void cancel() {
    if (!slicing) return;
    _slicingPlate?.cancelled = true;
    _stopSlice();
    _notify();
  }

  void _stopSlice() {
    if (_run case final run? when slicing) _runner.stop(run);
    phase = SlicePhase.idle;
  }

  /// After any change to what would be printed: remembers it, and stops a slice of what it was before.
  void _afterChange() {
    for (final plate in _plates) {
      // A plate that is not shown changes too: a linked copy on it, a part that came or went, a setting.
      final now = _whatOf(plate);
      if (plate != _plate && plate.about == now) continue;
      plate
        ..about = now
        ..problem = null
        ..cancelled = false;
    }
    _check();
    if (_slicingPlate case final plate? when slicing && (!_plates.contains(plate) || _slicingWhat != _whatOf(plate))) _stopSlice();
    final now = _current;
    // While the app is on its own and shows a plate made for the server's printer, that is nobody's choice for next time.
    if (now != null && !(onDevice && _whyNotHere(_setup!.printer) != null)) {
      if (_asChosen() != _notChosen) {
        _notChosen = null;
        unawaited(store.setChoice(offline: onDevice, SlicerChoice(printer: now.printer, printerName: _setup!.printer.name, filament: now.filament, quality: now.quality, changed: _changed, rung: _rung, matters: _priority.name)));
      }
    }
    _saveSoon();
    _notify();
  }

  // ---------------------------------------------------------------------------------------------- the best way up

  /// Whether this server can look for ways up at all.
  bool get offersWaysUp => _features.contains(kSendFeature);

  PlatePart? get _partToTurn => selected ?? (parts.length == 1 ? parts.single : null);

  /// Also for a part that does not fit where it stands: another way up may.
  bool get canFindWaysUp =>
      offersWaysUp && stage == SlicerStage.ready && _wanted == null && _partToTurn != null && !slicing && !opening && canEdit && !saving;

  WaysUpSearch? _search;

  /// Whoever asks must dispose of it. Nothing else on this screen should change meanwhile: it is made to be shown over it.
  WaysUpSearch? findWaysUp() {
    final part = _partToTurn, setup = _setup;
    if (part == null || setup == null || !canFindWaysUp) return null;
    _search?.stop();
    _ahead.hold();
    return _search = WaysUpSearch(
      runner: _runner,
      part: part,
      printer: setup.printer.sent,
      filament: setup.filament.sent,
      quality: setup.quality.id,
      settings: settings,
      now: part.problem == null ? part.placement : null,
      stand: (matrix) => _standAs(part, matrix),
      model: part.placement.scale == 1 && !part.placement.mirrored ? null : () async => part.model.sizedAs(part.placement, await _ourFolder()),
      onOver: () => scheduleMicrotask(_notify), // not at once: what shows it is just being taken down
    );
  }

  /// The placement a matrix from the server gives, and before it the same where the part is now, if it fits there.
  Future<({Placement at, Placement? middle})> _standAs(PlatePart part, List<double> m) async {
    final tilt = [m[0], m[1], m[2], m[4], m[5], m[6], m[8], m[9], m[10]];
    final was = part.placement, foot = await part.model.footprint(tilt, like: was);
    final here = Placement(tilt: tilt, foot: foot, x: was.x, y: was.y, scale: was.scale, mirrored: was.mirrored);
    final middle = here.movedTo(m[3] + foot.middle.x, m[7] + foot.middle.y);
    final others = _othersOf(part);
    if (_rules!.problem(here, part.model.mesh.positions) != null || others.any(here.overlaps)) {
      return (at: others.isEmpty ? middle : _free(here, others) ?? middle, middle: null);
    }
    // The middle is no second chance when the part is there already, or when another part may be.
    final another = (middle.x - here.x).abs() > 1 || (middle.y - here.y).abs() > 1;
    return (at: here, middle: another && others.isEmpty ? middle : null);
  }

  /// Stands the part as [way] has it, with supports on or off as it was sliced: one undo step for both. Its result is then the result on
  /// the screen, unless something else is not as it was.
  void chooseWayUp(WaysUpSearch search, WayUp way) {
    final part = search.part, done = way.result;
    if (done == null || !parts.contains(part) || slicing || !canEdit || saving) return;
    final supportsBefore = setting(SettingName.supports);
    // The setting is for every part on every plate: what this one can do without, another may need.
    final others = _allParts.any((other) => other.link != part.link);
    final supports = way.supports || (others && supportsBefore == 'on') ? 'on' : 'off';
    _change(
      () {
        if (!part.placement.sameAs(way.placement)) _set(part, way.placement);
        if (supportsBefore != supports) _put(SettingName.supports, supports);
        if (parts.length > 1) return;
        _plate.knowSupports(way.supports);
        final now = _setup!;
        if (_sameSent([now.printer.sent, now.filament.sent, now.quality.id], [search.printer, search.filament, search.quality]) && mapEquals(settings, search.settingsOf(way))) {
          if (search.takeJob(way) case final job?) _ahead.keep(_sliceOf(settings), done, job, took: way.took);
          _showWhatIsDone(); // at once: looking ahead waits until the search is taken down
        }
      },
      supports: supportsBefore == supports ? null : supportsBefore,
    );
  }

  // ---------------------------------------------------------------------------------------------- the file, and its cost

  bool saving = false;

  String get fileName {
    if (parts.isEmpty) return gcodeFileName('');
    final part = parts.first;
    // The number that only tells copies apart is not part of the name.
    final name = part.name.replaceFirst(RegExp(r' \d+(?=\.[^.]*$|$)'), '');
    return gcodeFileName(name == part.model.name ? name : part.name, plate: _plates.length > 1 ? numberOf(_plate) : null);
  }

  /// Fetches the finished file. Null when it did not arrive ([sliceProblem] says why) or when something was changed meanwhile.
  Future<File?> fetchFile() async {
    final plate = _plate, job = plate.jobId, what = plate.resultOf;
    if (!canSave || job == null) return null;
    saving = true;
    plate.problem = null;
    _notify();
    final file = await _printFile(plate);
    // Sharing moves the file away, so whatever is reading it finishes first. Asked for after the file: the layers may have been asked
    // for while it was on its way, or again for another plate.
    while (_reading != null) {
      await _reading;
    }
    saving = false;
    _notify();
    return _disposed || plate != _plate || job != plate.jobId || what != _whatIsShown ? null : file;
  }

  /// The finished file of each plate that has been asked for, so that it comes from the server once.
  final Map<Plate, ({String job, Future<File?> file})> _files = {};
  int _fileCount = 0;

  /// The finished file of [plate]'s result, from here if it has been fetched. Null when it did not arrive: the plate then has the problem.
  Future<File?> _printFile(Plate plate) async {
    final job = plate.jobId, done = plate.result;
    if (job == null || done == null) return null;
    final name = fileName;
    final kept = _files[plate];
    if (kept != null && kept.job == job) {
      final file = await kept.file;
      try {
        if (file != null && await file.length() == done.gcodeBytes) {
          // The parts may have been named since.
          if (file.uri.pathSegments.last == name) return file;
          final renamed = await file.rename('${file.parent.path}${Platform.pathSeparator}$name');
          _files[plate] = (job: job, file: Future.value(renamed));
          return renamed;
        }
      } on FileSystemException {
        // Gone, as when it was shared: fetched again.
      }
      // Another call may have asked for it again meanwhile.
      if (_files[plate]?.file != kept.file) return _printFile(plate);
    }
    final old = _files[plate];
    final file = _fetchInto(plate, job, done, name);
    _files[plate] = (job: job, file: file);
    if (old != null) unawaited(old.file.then((f) async => f?.parent.delete(recursive: true)).then((_) {}, onError: (_) {}));
    final got = await file;
    // Asked again next time.
    if (got == null && _files[plate]?.file == file) _files.remove(plate);
    return got;
  }

  Future<File?> _fetchInto(Plate plate, String job, SliceResult done, String name) async {
    final what = plate.resultOf;
    try {
      // A folder of its own: two results of one plate have the same name.
      final folder = await Directory('${(await _ourFolder()).path}${Platform.pathSeparator}file-${_fileCount++}').create();
      final file = File('${folder.path}${Platform.pathSeparator}$name');
      await api.fetchGcode(job, file, expectedBytes: done.gcodeBytes);
      return file;
    } on SlicerApiException catch (e) {
      if (job == plate.jobId) {
        plate.problem = e;
        // The server keeps a file for a while only. Slice is then the way on, not Save.
        if (e.code == 'unknown_job') {
          if (what != null) _ahead.lose(what);
          plate.dropResult();
        }
      }
    } on FileSystemException catch (e) {
      plate.problem = SlicerApiException('disk', message: "This device couldn't keep the file: ${e.osError?.message ?? e.message}.");
    }
    return null;
  }

  // ---------------------------------------------------------------------------------------------- looking through the layers

  /// The layers of the finished print, while they are looked at.
  LayerView? get layers => _layers;
  LayerView? _layers;

  bool get canSeeLayers => result != null && !outOfDate && _wanted == null && !opening;

  /// What the last file read came to: looking again needs no reading.
  ({String job, GcodeLayers data})? _lastRead;

  /// Over when the file being read has been.
  Future<void>? _reading;

  Future<void> showLayers() async {
    final plate = _plate, job = plate.jobId;
    if (_layers != null || !canSeeLayers || job == null) return;
    final view = _layers = LayerView(job, wallsAlike: onDevice);
    plate.problem = null;
    if (_lastRead case (job: final last, :final data) when last == job) {
      view.ready(data);
      return _notify();
    }
    _lastRead = null;
    _notify();
    // One file at a time: two of them might not fit in a phone's memory.
    final before = _reading;
    final over = Completer<void>();
    _reading = over.future;
    try {
      await before;
      if (_disposed || _layers != view) return;
      // The visit before this one may have just read it.
      if (_lastRead case (job: final last, :final data) when last == job) {
        view.ready(data);
        return _notify();
      }
      // Twice at most: sharing can move the file away before it is opened, and it is then fetched again.
      for (var again = true;; again = false) {
        final file = await _printFile(plate);
        if (_disposed || _layers != view) return _notify();
        if (file == null) {
          view.fail(plate.problem?.message ?? "The print file couldn't be fetched.");
          return _notify();
        }
        // Let go of before, so that two files' lines are not held at once.
        _lastRead = null;
        try {
          final data = await _readLayers(file.path);
          if (_disposed) return;
          // Kept also when this visit is over: the next one needs no reading.
          _lastRead = (job: job, data: data);
          if (_layers != view) return;
          view.ready(data);
        } catch (error) {
          if (again && !_disposed && _layers == view && !await file.exists()) continue;
          // Such as a file that does not fit in this device's memory.
          view.fail("This device couldn't read the print file: $error");
        }
        return _notify();
      }
    } finally {
      over.complete();
      if (_reading == over.future) _reading = null;
    }
  }

  void hideLayers() {
    if (_layers == null) return;
    _layers = null;
    _notify();
  }

  /// Whether this is the first file for this printer and filament: worth staying to watch.
  bool get firstPrint => _setup != null && !store.usedBefore(_known(printer!.id, printer!.own), _known(filament!.id, filament!.own));

  /// One of the user's own counts as new again once a number in it has been changed.
  static String _known(String id, MyProfile? own) => own == null ? id : '$id ${jsonEncode(own.toOrder())}';

  /// What a file is for, taken before the save dialog opens: the choices can change behind it.
  ({String printer, String filament, double seconds, bool first, List<String> notes})? get fileFacts {
    final setup = _setup, done = result;
    return setup == null || done == null ? null : (printer: _known(setup.printer.id, setup.printer.own), filament: _known(setup.filament.id, setup.filament.own), seconds: done.seconds, first: firstPrint, notes: done.notes);
  }

  Future<void> noteSaved({required String printer, required String filament}) => store.setUsed(printer, filament);

  double? get pricePerKg => filament == null ? null : store.price(filament!.id);

  /// Asked once for each filament, when there is a result to put a price on.
  bool get asksPrice => result != null && filament != null && !store.wasAsked(filament!.id);

  Future<void> setPrice(double? perKg, {String? currency}) async {
    final id = filament?.id;
    if (id == null) return;
    if (currency != null) await store.setCurrency(currency.trim());
    await store.setPrice(id, perKg);
    _notify();
  }

  String? get costText {
    final price = pricePerKg, done = result;
    return price == null || done == null ? null : formatCost(done.grams, price, store.currency);
  }

  // ---------------------------------------------------------------------------------------------- parts of a design

  /// Whether this server can turn a body of a design into a part, and give its shape back.
  bool get takesDesigns => offline == null && _features.contains(kSendFeature) && _features.contains(kModelFilesFeature);

  /// Puts bodies of the open design on the plate shown. False when it could not: [openProblem] says why.
  Future<bool> addFromDesign(OpenDesign design, List<BodyRef> bodies, {PlaceAs placeAs = PlaceAs.apart}) async {
    if (printer == null || bodies.isEmpty) return false;
    _endOpening();
    final turn = ++_openTurn, plate = _plate.id, joined = placeAs == PlaceAs.oneObject && bodies.length > 1;
    bool over() => _disposed || turn != _openTurn;
    opening = true;
    openProblem = null;
    _notify();
    final found = <({LoadedModel model, DesignSource? source})>[];
    void drop() {
      for (final one in found) {
        _discard(one.model);
      }
    }

    String? wrong, pieces;
    try {
      if (offline case final e?) throw e;
      if (!takesDesigns) throw SlicerApiException(kNoSlicer, message: 'This server is too old to take parts from a design. Update it.');
      _refuseMany(bodies.length, joined: joined, fewer: 'Send fewer');
      if (joined) {
        if (!_features.contains(kJoinFeature)) throw SlicerApiException(kNoSlicer, message: kJoinNeedsUpdate);
        _stopOpening = Completer<void>();
        openingOnServer = 'Joining ${bodies.length} parts…';
        _notify();
      }
      final made = await api.designModels(design, bodies);
      if (joined) {
        final whole = over() ? null : await _joined(api, [for (final one in made) one.modelId], design.name.isEmpty ? 'Assembly' : design.name, _stopOpening!.future, over);
        if (whole == null) return false;
        found.add((model: whole.model, source: JoinedLink(design: design.token, file: design.file, of: [for (final one in made) one.joined])));
        pieces = whole.pieces;
      } else {
        for (final one in made) {
          if (over()) {
            drop();
            return false;
          }
          found.add((model: await _fetchBody(one), source: one.linkTo(design)));
        }
      }
      _heard(design, _states(made));
    } catch (e) {
      wrong = e is FormatException ? e.message : (e is FileSystemException ? "This device couldn't keep the file: ${e.osError?.message ?? e.message}." : '$e');
    }
    if (over() || wrong != null) {
      drop();
      if (over()) return false;
      _endOpening();
      opening = false;
      openProblem = "Couldn't get ${bodies.length == 1 ? 'the part' : 'the parts'} from the design. $wrong";
      _notify();
      return false;
    }
    _endOpening();
    if (pieces != null) partsNotice = pieces;
    _addNew(found, plate, together: placeAs == PlaceAs.sideBySide);
    return true;
  }

  int _fetched = 0;

  /// The server that slices has it already.
  Future<LoadedModel> _fetchBody(DesignModel body) async => (await _fetchModel(api, body.modelId, body.name, body.triangles))..modelId = body.modelId;

  Future<LoadedModel> _fetchModel(SlicerApi from, String id, String name, int triangles, {ModelPose? pose}) async {
    await MeshViewerPreferences.load();
    final sent = File('${(await _ourFolder()).path}${Platform.pathSeparator}body-${_fetched++}.stl');
    try {
      await from.fetchModel(id, sent, triangles: triangles);
      return await _loader(
        path: sent.path,
        name: name,
        extension: 'stl',
        unit: ModelUnit.millimetres,
        folder: await _modelFolder(),
        maxDrawnTriangles: MeshViewerPreferences.maxTriangles,
        pose: pose,
      );
    } finally {
      unawaited(sent.delete().then((_) {}, onError: (_) {}));
    }
  }

  /// The design [_shapes] is about, and how each of its bodies is there: null for one that has gone. Only of those asked for.
  OpenDesign? _design;
  final Map<BodyRef, BodyState?> _shapes = {};
  int _designTurn = 0;
  final Duration _designPause;
  Stopwatch? _sinceCheck;

  void _heard(OpenDesign design, Map<BodyRef, BodyState> made, {Iterable<BodyRef> gone = const []}) {
    if (_design != design) {
      _shapes.clear();
      _knownGone.clear();
    }
    _design = design;
    _shapes.addAll(made);
    for (final body in gone) {
      _shapes[body] = null;
    }
  }

  static Map<BodyRef, BodyState> _states(List<DesignModel> made) => {for (final one in made) one.body: one.state};

  DesignNews newsOf(PlatePart part) {
    final source = part.source;
    // Without the server nobody can say whether it still is so, nor fetch the new one.
    if (source == null || !takesDesigns || _design?.made(source) != true || !source.bodies.every(_shapes.containsKey)) return DesignNews.none;
    return source.newsFrom(_shapes);
  }

  /// The bodies of [part], if it is one object of several, that are no longer in the design: its Update leaves them out.
  List<String> goneFrom(PlatePart part) => switch (part.source) {
        final JoinedLink source when newsOf(part) == DesignNews.newer => source.goneFrom(_shapes),
        _ => const [],
      };

  /// On every plate.
  List<PlatePart> partsWith(DesignNews news) => [for (final part in _allParts) if (newsOf(part) == news) part];

  /// Those the user was told about already.
  final Set<BodyRef> _knownGone = {};

  /// Parts whose body is no longer in the design, until the user has seen it.
  List<PlatePart> get newlyGone => [for (final part in partsWith(DesignNews.gone)) if (!part.source!.bodies.every(_knownGone.contains)) part];

  void dropGone() {
    _knownGone.addAll([for (final part in partsWith(DesignNews.gone)) ...part.source!.bodies]);
    _notify();
  }

  /// The open design, when parts on these plates came from it.
  OpenDesign? get _designHere {
    final design = OpenDesign.current;
    return design != null && _allParts.any((part) => design.made(part.source)) ? design : null;
  }

  /// Asks what has become of the bodies on the plates in the design they were sent from, if that is still open. Quiet when it cannot tell.
  /// With [unlessJustNow], not again within [_designPause]: a window on a PC comes back at every click in it.
  Future<void> checkDesign({bool unlessJustNow = false}) async {
    if (unlessJustNow && (_sinceCheck?.elapsed ?? _designPause) < _designPause) return;
    if (OpenDesign.current != _design) {
      _shapes.clear();
      _design = null; // it is closed, and would keep its whole screen in memory
    }
    final design = _designHere, turn = ++_designTurn;
    if (design == null || !takesDesigns) return;
    _sinceCheck = Stopwatch()..start();
    try {
      final bodies = {for (final part in _allParts) if (part.source case final s? when design.made(s)) ...s.bodies}.toList();
      final (made, gone) = await _askDesign((left) async {
        final states = await api.designStates(design, left);
        return [for (final (i, body) in left.indexed) (body, states[i])];
      }, bodies, () => _disposed || turn != _designTurn);
      if (_disposed || turn != _designTurn || OpenDesign.current != design) return;
      _heard(design, {for (final (body, state) in made) body: state}, gone: gone);
      _notify();
    } on SlicerApiException {
      // It is only an offer: the next look may do better.
    }
  }

  /// The bodies as they are now, and those that are no longer solids in the design. The server names one of these at a time.
  /// Asks no more once it is [over].
  Future<(List<T>, List<BodyRef>)> _askDesign<T>(Future<List<T>> Function(List<BodyRef> left) ask, List<BodyRef> bodies, bool Function() over) async {
    final made = <T>[], gone = <BodyRef>[];
    // Objects of many bodies can come to more than the server takes at once.
    for (var from = 0; from < bodies.length; from += kMostBodies) {
      final left = bodies.sublist(from, math.min(from + kMostBodies, bodies.length));
      while (left.isNotEmpty && !over()) {
        try {
          made.addAll(await ask([...left]));
          break;
        } on SlicerApiException catch (e) {
          final at = int.tryParse(RegExp(r'^bodies\[(\d+)\]$').firstMatch(e.field ?? '')?.group(1) ?? '');
          if ((e.code != 'unknown_body' && e.code != 'not_solid')) rethrow;
          // Nothing solid at all is said of the whole design, not of one body.
          if (at == null || at >= left.length) {
            gone.addAll(left);
            break;
          }
          gone.add(left.removeAt(at));
        }
      }
    }
    return (made, gone);
  }

  /// Newer models are being fetched.
  bool updating = false;

  /// Ends the wait for bodies to be joined again. The parts are then left as they are.
  Completer<void>? _stopUpdate;

  /// Whether [cancelOpening] ends what [updateFromDesign] does.
  bool get updateCanStop => updating && _stopUpdate != null;

  /// Swaps the parts that changed in the design, or only those that are the same in it as [only], for what they are there now. Each keeps
  /// its place, its turn, its size, the way up it stands, and its copies. One undo step.
  Future<void> updateFromDesign([PlatePart? only]) async {
    final design = _designHere;
    // One of each: copies are the same.
    final wanted = {for (final part in partsWith(DesignNews.newer)) if (only == null || part.source!.subject == only.source?.subject) part.source!.subject: part.source!};
    if (design == null || wanted.isEmpty || !canEdit || saving || opening) return;
    final stop = Completer<void>();
    bool over() => _disposed || stop.isCompleted;
    updating = true;
    if (wanted.values.any((source) => source is JoinedLink)) _stopUpdate = stop;
    toolProblem = null;
    _notify();
    final swaps = <String, ({DesignSource source, LoadedModel model, String? pieces})>{};
    // By how each part stood and how what it was made of was turned: copies must go on sharing one footprint.
    final feet = <(Footprint, String), (Turn3, Footprint)>{};
    var now = <BodyRef, BodyState?>{};
    bool swapped(PlatePart part) => design.made(part.source) && swaps.containsKey(part.source!.subject) && part.source!.newsFrom(now) == DesignNews.newer;
    String? wrong;
    // Those that could not be fetched or joined. The others are updated all the same.
    final failed = <String>[];
    var unanswered = 0;
    String said(Object e) => e is FormatException ? e.message : '$e';
    try {
      final (made, gone) = await _askDesign((left) => api.designModels(design, left), {for (final source in wanted.values) ...source.bodies}.toList(), over);
      now = {..._states(made), for (final body in gone) body: null};
      _heard(design, _states(made), gone: gone);
      final by = {for (final one in made) one.body: one};
      for (final MapEntry(key: subject, value: source) in wanted.entries) {
        if (over()) break;
        final left = [for (final body in source.bodies) if (by[body] case final one?) one];
        if (left.isEmpty) continue;
        final first = _allParts.firstWhere((part) => design.made(part.source) && part.source!.subject == subject);
        // Twice in a row it is the server, not the part: the rest would each wait for it as long.
        if (unanswered > 1) {
          failed.add(first.name);
          continue;
        }
        try {
          switch (source) {
            case DesignLink():
              swaps[subject] = (source: left.single.linkTo(design), model: await _fetchBody(left.single), pieces: null);
            case JoinedLink():
              final link = JoinedLink(design: design.token, file: design.file, of: [for (final one in left) one.joined]);
              if (left.length == 1) {
                swaps[subject] = (source: link, model: await _fetchBody(left.single), pieces: null);
                break;
              }
              final whole = await _joined(api, [for (final one in left) one.modelId], first.model.name, stop.future, over);
              if (whole != null) swaps[subject] = (source: link, model: whole.model, pieces: whole.pieces);
          }
          for (final part in _allParts.where(swapped).toList()) {
            final source = part.source!, at = part.placement, key = (at.foot, source.standing);
            if (source.subject != subject || feet.containsKey(key)) continue;
            final swap = swaps[subject]!;
            final (before, after) = turnedBetween(source, swap.source);
            final tilt = tiltAfter(at, before, after);
            feet[key] = (tilt, await swap.model.footprint(tilt, like: at));
          }
          unanswered = 0;
        } catch (e) {
          if (swaps.remove(subject) case final swap?) _discard(swap.model);
          failed.add(first.name);
          wrong ??= said(e);
          unanswered = e is SlicerApiException && e.code == kNoAnswer ? unanswered + 1 : 0;
        }
      }
      if (wrong != null) wrong = "Couldn't update ${swaps.isEmpty ? 'from the design' : (failed.length > 3 ? '${failed.length} parts' : failed.join(', '))}. $wrong";
    } catch (e) {
      wrong = "Couldn't update from the design. ${said(e)}";
    }
    _stopUpdate = null;
    if (_disposed) return;
    updating = false;
    if (swaps.isEmpty || stop.isCompleted) {
      for (final swap in swaps.values) {
        _discard(swap.model);
      }
      if (!stop.isCompleted) toolProblem = wrong;
      return _notify();
    }
    _models.addAll([for (final swap in swaps.values) swap.model]);
    final pieces = [for (final swap in swaps.values) if (swap.pieces case final said?) said];
    if (pieces.isNotEmpty) partsNotice = pieces.join(' ');
    final changed = <PlatePart>[], fitted = {for (final part in _allParts) if (part.problem == null) part};
    _change(() {
      for (final part in _allParts.where(swapped).toList()) {
        final swap = swaps[part.source!.subject]!, stands = feet[(part.placement.foot, part.source!.standing)];
        if (stands == null) continue;
        part
          ..model = swap.model
          ..source = swap.source
          ..placement = part.placement.tipped(stands.$1, stands.$2);
        changed.add(part);
      }
    });
    final bad = [for (final part in changed) if (part.problem != null && fitted.contains(part)) part.name];
    if (bad.isNotEmpty || wrong != null) {
      toolProblem = [
        if (wrong != null) wrong,
        if (bad.isNotEmpty) bad.length == 1 ? '${bad.single} was updated, and no longer fits where it stands.' : '${bad.length} parts were updated, and no longer fit where they stand.',
      ].join(' ');
      _notify();
    }
  }

  // ---------------------------------------------------------------------------------------------- the plate saves itself

  /// Null: nothing is kept.
  final PrintStore? prints;
  final Duration _saveAfter;
  Timer? _toSave;

  /// The saved print this is, once it has one, and what the user calls it.
  String? _printId;
  String? _printName;
  String? get printId => _printId;

  /// The files it was ever written with, and files that go when it is written again.
  final Set<String> _savedFiles = {};
  final Set<File> _unneeded = {};

  /// Why the plate could not be kept, once.
  String? keepProblem;

  void dropKeepProblem() {
    keepProblem = null;
    _notify();
  }

  /// Where models are written: into the saved print itself, so that a large one is on the disk once.
  Future<Directory> _modelFolder() async {
    final store = prints;
    if (store == null) return _ourFolder();
    try {
      return await store.folderFor(_printId ??= PrintStore.newId());
    } catch (_) {
      return _ourFolder();
    }
  }

  /// Something changed since it was last written.
  bool _unsaved = false;

  void _saveSoon() {
    if (prints == null || _disposed) return;
    _unsaved = true;
    _toSave?.cancel();
    _toSave = Timer(_saveAfter, () => unawaited(_saveNow()));
  }

  static String _nameOf(File file) => file.path.split(Platform.pathSeparator).last;

  /// The save under way, or the last one.
  Future<bool>? _saving;

  /// Whether the plates are safely kept as they are now, so that others may take their place. When not, [keepProblem] says why.
  Future<bool> _keep() async {
    await _savesDone();
    _keepFails = 0;
    while (_unsaved && hasParts && _setup != null && !_disposed) {
      if (!await _saveNow()) return false;
      await _savesDone();
    }
    return true;
  }

  /// Also those that begin while waiting: nothing is unsaved while one is under way, though it can still fail.
  Future<void> _savesDone() async {
    Future<bool>? last;
    while (last != _saving) {
      last = _saving;
      await last;
    }
  }

  Future<bool> _saveNow() {
    final before = _saving, now = _write();
    // One that has nothing to write must not hide one that is still under way.
    return _saving = before == null ? now : before.then((_) => now);
  }

  /// Writes the plates as they are now. An emptied plate is not written over what it was: only the next visit begins with an empty one.
  /// False when they could not be written.
  Future<bool> _write() async {
    _toSave?.cancel();
    _toSave = null;
    final to = prints, setup = _setup;
    if (to == null || setup == null || !_unsaved) return true;
    // One still being opened is not an empty plate, and neither is one that was never filled.
    if (!hasParts) {
      if (!opening && _printId != null) await store.setOpenPrint(null);
      return true;
    }
    _unsaved = false;
    final id = _printId ??= PrintStore.newId(), centre = _rules!.bounds.centre;
    // A drag under way is where it began until it ends.
    Placement at(PlatePart part) => _dragged?.part == part ? _dragged!.from : part.placement;
    final models = {for (final part in _allParts) part.model}.toList(), full = [for (final plate in _plates) if (plate.parts.isNotEmpty) plate];
    final saved = SavedPrint(
      id: id,
      name: _printName,
      title: _allParts.first.name,
      changed: DateTime.now(),
      setup: SavedSetup(
        printer: setup.printer,
        filament: setup.filament,
        quality: setup.quality,
        defaults: setup.defaults,
        changed: Map.of(_changed),
        elsewhere: Map.of(_elsewhere),
        rung: _rung,
        matters: _priority.name,
      ),
      models: [for (final model in models) (file: _nameOf(model.stl), name: model.name, unit: model.unit)],
      shown: math.max(0, full.indexOf(_plate)),
      plates: [
        for (final plate in full)
          [
            for (final part in plate.parts)
              (
                model: models.indexOf(part.model),
                name: part.name,
                link: part.link,
                kept: part.kept,
                tilt: at(part).tilt,
                scale: at(part).scale,
                mirrored: at(part).mirrored,
                turn: at(part).turn,
                x: at(part).x - centre.x,
                y: at(part).y - centre.y,
                source: part.source,
              ),
          ],
      ],
    );
    final drop = _unneeded.toList();
    _savedFiles.addAll([for (final model in saved.models) model.file]);
    try {
      // Before it is there: whoever looks for it waits for its turn behind this.
      unawaited(store.setOpenPrint(id));
      await to.save(saved, models: [for (final model in models) model.stl], drop: drop);
      _unneeded.removeAll(drop);
      _keepFails = 0;
      return true;
    } catch (e) {
      _unsaved = true;
      if (_disposed || _keepFails++ > 0) return false;
      keepProblem = "This plate can't be kept on this device: ${e is FileSystemException ? e.osError?.message ?? e.message : e}.";
      _notify();
      return false;
    }
  }

  int _keepFails = 0;

  /// The files of this print that no saved plate names, when its models are no longer wanted here.
  void _leavePrint() {
    final id = _printId, to = prints;
    if (id == null || to == null) return;
    unawaited(to.forget(id, [for (final file in {..._unneeded, for (final model in _models) model.stl}) if (!_savedFiles.contains(_nameOf(file))) file]).then((_) {}, onError: (_) {}));
  }

  bool get canChangePrint => (canEdit || _rules == null) && !opening && !saving && _wanted == null && stage != SlicerStage.loading;

  Future<SavedPrints> recentPrints() async {
    // As the one on the screen is now.
    await _saveNow();
    return await prints?.all() ?? (prints: const <SavedPrint>[], unreadable: 0, unreadableBytes: 0);
  }

  /// The saved print that is being read just now.
  String? _comingId;

  /// Whether this print is the one on the plate, or about to be: it is not to be deleted.
  bool holdsPrint(String id) => id == _printId || id == _comingId || (!_cameBack && _printId == null && id == store.openPrint);

  Future<void> deletePrint(String id) async {
    if (!holdsPrint(id)) await prints?.delete(id);
  }

  Future<void> deleteOtherPrints() async => prints?.deleteAll(keep: {for (final id in [_printId, _comingId, store.openPrint]) if (id != null && holdsPrint(id)) id});

  /// Puts this print away and begins with an empty plate. False when it cannot: the plate then stays, since it is nowhere else.
  Future<bool> newPrint() async {
    if (!canChangePrint || !await _keep() || _disposed || !canChangePrint) return false;
    _clear();
    _elsewhere = {};
    // Nobody set them for the new one.
    if (_instead?.what == _wholeSetup) _instead = null;
    partsNotice = null;
    // The new one has the same printer.
    _noticeWithoutPrint();
    await store.setOpenPrint(null);
    _afterChange();
    return true;
  }

  void _clear() {
    _stopSlice();
    _leavePrint();
    _undo.clear();
    _redo.clear();
    _models.clear();
    _unneeded.clear();
    _savedFiles.clear();
    _checked.clear();
    _pairs.clear();
    _alone.clear();
    _fixes.clear();
    _printId = null;
    _printName = null;
    _plates = [Plate(_nextPlate++)];
    _show(_plates.single);
  }

  Future<void> renamePrint(String id, String name) async {
    final tidy = name.trim();
    if (id == _printId) _printName = tidy.isEmpty ? null : tidy;
    await prints?.rename(id, tidy.isEmpty ? null : tidy);
  }

  /// Opens a saved print in place of this one, which stays among the saved ones. False when it cannot be read.
  Future<bool> openPrint(String id) async {
    final from = prints;
    if (from == null || id == _printId || !canChangePrint) return id == _printId;
    _comingId = id;
    try {
      if (!await _keep() || _disposed) return false;
      final found = await from.open(id).then((f) => f, onError: (_) => null);
      if (_disposed || !canChangePrint) return false;
      if (found == null) {
        openProblem = "This print can't be read any more.";
        _notify();
        return false;
      }
      // Once more: reading a large print takes a while, and the plate can be changed meanwhile.
      if (!await _keep() || _disposed || !canChangePrint) return false;
      _clear();
      await _openFound(found);
    } finally {
      _comingId = null;
    }
    if (_disposed) return false;
    unawaited(checkDesign());
    return true;
  }

  /// [found] on the plate, with its own printer and settings as far as the server has them. Not [picked]: see [_notChosen].
  Future<void> _openFound((SavedPrint, List<File>) found, {bool picked = true}) async {
    final saved = found.$1.setup;
    bool? done = true;
    opening = true; // nothing else is to come between
    _replaced = null;
    final notHere = onDevice ? _whyNotHere(saved.printer) : null;
    if (notHere != null) {
      _useSaved(saved);
      _goOffline(notHere);
    } else if (!onDevice && (offline != null || _setup == null)) {
      _useSaved(saved);
      if (offline ?? setupProblem case final e?) _goOffline(e);
    } else {
      // The app has no setup of its own yet when the printer chosen last is not here: this print's may be.
      final none = _setup == null;
      none ? _useSaved(saved) : _useSettings(saved);
      done = await _restore(_Setup.saved(saved), fresh: none || offline != null, picked: picked);
      if (_disposed) return;
      if (done == false) {
        final e = setupProblem!;
        _useSaved(saved);
        _goOffline(e);
      }
    }
    // Shown for another printer, it is not written over what it was made for.
    await _putBack(found, leave: done == null || _replaced != null);
  }

  static PrintPriority _priorityNamed(String? name) => PrintPriority.values.where((p) => p.name == name).firstOrNull ?? PrintPriority.balanced;

  bool _cameBack = false;

  /// The plate as it was left, the first time this screen is ready.
  Future<void> _comeBack() async {
    final id = store.openPrint;
    if (_cameBack || hasParts || opening || id == null) return;
    final turn = ++_openTurn;
    opening = true;
    _notify();
    final found = await _lastPrint(id);
    if (_disposed || turn != _openTurn) return;
    if (found != null) return _openFound(found, picked: false);
    opening = false;
    _notify();
  }

  Future<(SavedPrint, List<File>)?> _lastPrint(String id) async {
    _cameBack = true;
    _comingId = id;
    final found = await prints?.open(id).then((f) => f, onError: (_) => null);
    if (found == null) _comingId = null;
    return found;
  }

  /// The same with no server: the printer, too, is as it was saved.
  Future<void> _showSaved() async {
    final id = store.openPrint;
    if (_cameBack || id == null) return;
    final found = await _lastPrint(id);
    if (found == null || _disposed) return;
    _useSaved(found.$1.setup);
    _replaced = null;
    await _putBack(found);
    if (!hasParts) _setup = null;
  }

  void _useSaved(SavedSetup saved) {
    _setup = _Setup.saved(saved);
    _rules = PlateRules(saved.printer);
    _useSettings(saved);
  }

  void _useSettings(SavedSetup saved) {
    _changed = Map.of(saved.changed);
    _elsewhere = Map.of(saved.elsewhere);
    _rung = saved.rung.clamp(kSlowestRung, kFastestRung);
    _priority = _priorityNamed(saved.matters);
  }

  /// With [leave] the saved one stays as it is until the user changes something.
  Future<void> _putBack((SavedPrint, List<File>) found, {bool leave = false}) async {
    final (print, files) = found;
    final turn = ++_openTurn;
    opening = true;
    openProblem = partsNotice = null;
    _notify();
    await MeshViewerPreferences.load();
    final models = <int, LoadedModel>{}, feet = <String, Footprint>{};
    for (final (i, about) in print.models.indexed) {
      try {
        final model = await _reopener(files[i], name: about.name, unit: about.unit, maxDrawnTriangles: MeshViewerPreferences.maxTriangles);
        for (final part in print.plates.expand((plate) => plate)) {
          if (part.model != i || feet.containsKey(_shapeKey(part))) continue;
          final like = Placement(tilt: part.tilt, foot: model.foot, x: 0, y: 0, scale: part.scale, mirrored: part.mirrored);
          feet[_shapeKey(part)] = await model.footprint(part.tilt, like: like);
        }
        models[i] = model;
      } catch (_) {
        // A missing or damaged file: the other parts are still worth having.
      }
      if (_disposed || turn != _openTurn) return;
    }
    opening = false;
    _comingId = null;
    final centre = _rules!.bounds.centre, links = <int, int>{};
    var lost = 0;
    final plates = <Plate>[];
    for (final saved in print.plates) {
      final plate = Plate(_nextPlate++);
      for (final p in saved) {
        final model = models[p.model], foot = feet[_shapeKey(p)];
        if (model == null || foot == null) {
          lost++;
          continue;
        }
        final part = PlatePart(
          id: _nextPart++,
          model: model,
          source: p.source,
          name: p.name,
          link: links.putIfAbsent(p.link, () => _nextPart++),
          placement: Placement(tilt: p.tilt, foot: foot, x: centre.x + p.x, y: centre.y + p.y, turn: p.turn, scale: p.scale, mirrored: p.mirrored),
        )..kept = p.kept;
        plate.parts = [...plate.parts, part];
      }
      plates.add(plate);
    }
    final without = lost == 1 ? "One part of this print can't be read any more, and was left out." : "$lost parts of this print can't be read any more, and were left out.";
    if (lost > 0) partsNotice = without;
    final kept = [for (final plate in plates) if (plate.parts.isNotEmpty) plate];
    if (kept.isEmpty) {
      _replaced == null ? _noticeWithoutPrint() : _sayReplaced();
      return _notify();
    }
    _models.addAll(models.values);
    _printId = print.id;
    _printName = print.name;
    _savedFiles.addAll([for (final model in print.models) model.file]);
    _plates = kept;
    final shown = plates[print.shown];
    _show(kept.contains(shown) ? shown : kept.first);
    _sayReplaced();
    _afterChange();
    if (lost > 0 || leave) _unsaved = false;
    // Also when it is not written again: it is the one to come back to.
    unawaited(store.setOpenPrint(print.id));
  }

  static String _shapeKey(SavedPart p) => '${p.model} ${p.tilt} ${p.scale} ${p.mirrored}';

  // ----------------------------------------------------------------------------------------------

  void _notify() {
    if (_disposed) return;
    // Layers of another file than the one that would be saved are not left on the screen.
    if (_layers case final view? when result == null || outOfDate || _plate.jobId != view.job) _layers = null;
    _lookAhead();
    notifyListeners();
  }

  Future<void> _hangUp() async {
    Future<void> clear() async => _folder?.then((f) => f.delete(recursive: true)).then((_) {}, onError: (_) {});
    // What could not be written among the saved prints is copied there from the folder.
    await prints?.settled();
    // At once, since the app may be closed next; and again at the end, for what was still being written or read.
    await clear();
    for (final runner in [..._retired, _runner]) {
      await runner.settled();
    }
    if (!_asking) await _serverWork; // a question nobody is there to answer any more would keep it for ever
    while (_ending.isNotEmpty) {
      await Future.wait([..._ending]);
    }
    _server.close();
    _device?.close();
    await clear();
  }

  @override
  void dispose() {
    _stopSlice();
    _endOpening();
    if (_stopUpdate case final stop? when !stop.isCompleted) stop.complete();
    if (_arranging case final run?) _runner.stop(run);
    _search?.stop();
    _ahead.close();
    _layers = null;
    _lastRead = null;
    // As it is now, and only then what undo would still have needed.
    unawaited(_saveNow());
    _models.removeAll({for (final part in _allParts) part.model});
    _leavePrint();
    _disposed = true;
    unawaited(_hangUp());
    super.dispose();
  }
}
