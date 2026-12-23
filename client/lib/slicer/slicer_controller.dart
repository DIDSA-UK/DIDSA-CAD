/// The slicer screen's state, with no widgets: printer, filament, settings, the parts on the plate, the slice and its result.
///
/// Two rules hold it together. Nothing old is ever saved: a result knows what it was sliced from, and [SlicerController.canSave] is false
/// as soon as that is no longer what is on the screen. And answers may come late: every request carries a turn number, and one that has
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
import 'part_placement.dart';
import 'plate_geometry.dart';
import 'print_warnings.dart';
import 'slice_ahead.dart';
import 'slice_runner.dart';
import 'slicer_api.dart';
import 'slicer_files.dart';
import 'slicer_format.dart';
import 'slicer_part.dart';
import 'slicer_store.dart';
import 'time_ladder.dart';
import 'ways_up.dart';

export 'slice_runner.dart' show SlicePhase;

/// A model with more triangles than this (20 MB) is not sent before the user asks for a slice: it may be a phone's own data they pay for.
const int kMostSentUnasked = 400000;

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
enum PartTool { move, turn, layFlat }

typedef ModelLoader = Future<LoadedModel> Function({
  required String path,
  required String name,
  required String extension,
  required ModelUnit unit,
  required Directory folder,
  required int maxDrawnTriangles,
});

/// What is chosen: all of it changes at once, when the server has answered for all of it.
class _Setup {
  const _Setup({required this.printer, required this.filaments, required this.filament, required this.quality, required this.defaults});

  final PrinterDetails printer;
  final List<Filament> filaments;
  final Filament filament;
  final PrintQuality quality;
  final SlicerDefaults defaults;
}

/// Where every part stood. [supports] is there when the step also changed that setting: choosing a way up can.
typedef _Step = ({Map<int, Placement> at, Object? supports});

typedef _Wanted = ({String printer, String? filament, String? quality});

class SlicerController extends ChangeNotifier {
  SlicerController({
    required this.api,
    SlicerStore? store,
    Duration pollEvery = const Duration(milliseconds: 700),
    Duration patience = const Duration(minutes: 2),
    Duration pause = const Duration(milliseconds: 500),
    Duration bigFrom = const Duration(seconds: 10),
    ModelLoader? loader,
    Future<Directory> Function()? temporaryFolder,
  })  : store = store ?? SlicerStore(),
        _runner = SliceRunner(api, pollEvery: pollEvery, patience: patience),
        _loader = loader ?? loadModel,
        _temporaryFolder = temporaryFolder ?? getTemporaryDirectory {
    _ahead = SliceAhead(_runner, onChange: _notify, pause: pause, bigFrom: bigFrom);
  }

  final SlicerApi api;
  final SlicerStore store;
  final SliceRunner _runner;
  final ModelLoader _loader;
  final Future<Directory> Function() _temporaryFolder;

  /// The time slider's slices, and every finished one.
  late final SliceAhead _ahead;

  bool _disposed = false;
  Future<Directory>? _folder;

  // ---------------------------------------------------------------------------------------------- printer, filament, quality

  SlicerStage stage = SlicerStage.loading;
  SlicerInfo? info;
  List<PrinterSummary> printers = const [];

  /// What the server says it can do. Empty when it did not say.
  Set<String> _features = const {};
  _Setup? _setup;
  _Wanted? _wanted;
  int _setupTurn = 0;

  /// What went wrong while getting printers, filaments or settings. [retrySetup] tries again.
  SlicerApiException? setupProblem;

  PrinterDetails? get printer => _setup?.printer;
  List<Filament> get filaments => _setup?.filaments ?? const [];
  Filament? get filament => _setup?.filament;
  PrintQuality? get quality => _setup?.quality;
  double get wallLineMm => _setup?.defaults.wallLineMm ?? 0.4;

  /// True while a new printer, filament or quality is being fetched. The old one stays on the screen until then.
  bool get settingUp => _wanted != null && setupProblem == null;

  /// Whether the printer's own list entry says its start code can be read in full.
  bool get printerFullyCheckable => printers.where((p) => p.id == printer?.id).firstOrNull?.checked ?? true;

  Future<void> start() async {
    final turn = ++_setupTurn;
    stage = SlicerStage.loading;
    setupProblem = null;
    _notify();
    try {
      await store.load();
      if (!ApiConfig.isConfigured) throw SlicerApiException(kNoServer);
      final about = await api.info();
      if (!about.available) throw SlicerApiException('not_installed');
      // Only for what may be offered: a server that does not say is no reason to stop.
      final can = await api.features().then((all) => all, onError: (_) => const <String>{});
      final found = await api.printers();
      if (_disposed || turn != _setupTurn) return;
      if (found.isEmpty) throw SlicerApiException(kBadAnswer);
      info = about;
      _features = can;
      printers = orderedPrinters(found);
    } on SlicerApiException catch (e) {
      if (_disposed || turn != _setupTurn) return;
      setupProblem = e;
      stage = SlicerStage.unavailable;
      _notify();
      return;
    }
    final saved = store.choice;
    final known = printers.any((p) => p.id == saved.printer);
    _changed = known ? Map.of(saved.changed) : {};
    _rung = known ? saved.rung.clamp(kSlowestRung, kFastestRung) : 0;
    _priority = PrintPriority.values.where((p) => p.name == saved.matters).firstOrNull ?? PrintPriority.balanced;
    await _choose((printer: known ? saved.printer! : printers.first.id, filament: saved.filament, quality: known ? saved.quality : null), restoring: known);
  }

  Future<void> choosePrinter(String id) async {
    final now = _wanted ?? _current;
    if (now?.printer == id) return;
    await _choose((printer: id, filament: now?.filament, quality: null));
  }

  Future<void> chooseFilament(String id) async {
    final now = _wanted ?? _current;
    if (now == null || now.filament == id) return;
    await _choose((printer: now.printer, filament: id, quality: now.quality));
  }

  Future<void> chooseQuality(String id) async {
    final now = _wanted ?? _current;
    if (now == null) return;
    // Chosen again: back to that quality's own layer height.
    if (now.quality == id) return resetSetting(SettingName.layerHeight);
    await _choose((printer: now.printer, filament: now.filament, quality: id));
  }

  Future<void> retrySetup() async {
    final wanted = _wanted;
    if (stage != SlicerStage.ready || wanted == null) return start();
    await _choose(wanted);
  }

  /// Gives up on a choice that could not be fetched, and stays with what is on the screen.
  void dropSetupProblem() {
    _setupTurn++;
    _wanted = null;
    setupProblem = null;
    _notify();
  }

  _Wanted? get _current {
    final now = _setup;
    return now == null ? null : (printer: now.printer.id, filament: now.filament.id, quality: now.quality.id);
  }

  Future<void> _choose(_Wanted wanted, {bool restoring = false}) async {
    final turn = ++_setupTurn;
    _wanted = wanted;
    setupProblem = null;
    _notify();
    try {
      final before = _setup;
      final samePrinter = before != null && before.printer.id == wanted.printer;
      final details = samePrinter ? before.printer : await api.printer(wanted.printer);
      final all = samePrinter ? before.filaments : await api.filaments(wanted.printer);
      final chosen = bestFilament(all, wanted: wanted.filament, type: before?.filament.type, maker: details.maker);
      final quality = details.qualities.where((q) => q.id == wanted.quality).firstOrNull ??
          details.qualities.where((q) => q.id == details.defaultQuality).firstOrNull ??
          details.qualities.firstOrNull;
      if (details.outline.length < 3 || chosen == null || quality == null) {
        throw SlicerApiException('no_profile', message: 'The slicer has no filament or print settings for this printer. Choose another.');
      }
      final defaults = await api.defaults(printer: details.id, filament: chosen.id, quality: quality.id);
      if (_disposed || turn != _setupTurn) return;
      final next = _Setup(printer: details, filaments: all, filament: chosen, quality: quality, defaults: defaults);
      _movePartsToPlateOf(next.printer);
      _setup = next;
      if (before?.printer.id != next.printer.id) _rules = PlateRules(next.printer);
      _wanted = null;
      stage = SlicerStage.ready;
      _dropSettingsThatNoLongerFit(before: before, wanted: restoring ? wanted : null);
      _afterChange();
    } on SlicerApiException catch (e) {
      if (_disposed || turn != _setupTurn) return;
      setupProblem = e;
      if (_setup == null) stage = SlicerStage.unavailable;
      _notify();
    }
  }

  /// A part stays where it was, measured from the middle of the plate.
  void _movePartsToPlateOf(PrinterDetails next) {
    final before = _setup?.printer;
    if (before == null || before.id == next.id) return;
    // A drag still under way goes back to where it began, and moves with the rest.
    if (_dragged case final drag?) drag.part.placement = drag.before[drag.part.id]!;
    _dragged = null;
    final from = PlateBounds.of(before.outline).centre, to = PlateBounds.of(next.outline).centre;
    Placement moved(Placement p) => p.movedTo(p.x + to.x - from.x, p.y + to.y - from.y);
    for (final part in parts) {
      part.placement = moved(part.placement);
    }
    for (final steps in [_undo, _redo]) {
      steps.setAll(0, [for (final step in steps.toList()) (at: step.at.map((id, p) => MapEntry(id, moved(p))), supports: step.supports)]);
    }
  }

  // ---------------------------------------------------------------------------------------------- settings

  /// What the user set by hand. One that the time slider moves ([kLadderSettings]) is locked by being here, also at its usual value.
  Map<String, Object> _changed = {};

  /// Every setting as it will be sent: the profile's, what the slider makes of them, and what was set by hand.
  Map<String, Object> get settings => _settingsAt(_stop);
  Map<String, Object> _settingsAt(LadderStop? stop) => {...?_setup?.defaults.settings, ...?stop?.settings, ..._changed};

  Object? setting(String name) => _changed[name] ?? _stop?.settings[name] ?? defaultFor(name);
  double number(String name) => (setting(name) as num?)?.toDouble() ?? 0;
  Object? defaultFor(String name) => _setup?.defaults.settings[name];


  /// Not as the printer's profile has it, by hand or by the slider.
  bool isChanged(String name) => _setup != null && setting(name) != defaultFor(name);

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
    return switch (name) {
      SettingName.nozzle when p != null && value > p.maxNozzleC => "This printer's nozzle can go up to ${formatNumber(p.maxNozzleC)} °C.",
      SettingName.bed when p != null && value > p.maxBedC => "This printer's plate can go up to ${formatNumber(p.maxBedC)} °C.",
      SettingName.bed when value < 0 => 'Choose 0 or more.',
      SettingName.infill => between(0, 100, '%'),
      SettingName.walls => between(1, 10, ''),
      SettingName.nozzle || SettingName.speed || SettingName.layerHeight when value <= 0 => 'Choose more than 0.',
      _ => null,
    };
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
    if (defaultFor(name) == value && !kLadderSettings.contains(name)) {
      _changed.remove(name);
    } else {
      _changed[name] = value;
    }
  }

  /// Back to the printer's own. That is where the slider has it, or else it is locked there.
  void resetSetting(String name) {
    if (!_changed.containsKey(name) && !isChanged(name)) return;
    _changed.remove(name);
    if (isChanged(name)) _changed[name] = defaultFor(name)!;
    _afterChange();
  }

  /// A typed temperature belongs to its filament, and a speed or layer height to its printer and quality: carried over, 260 °C for one
  /// plastic would burn the next. The rest is about the part, and stays.
  void _dropSettingsThatNoLongerFit({_Setup? before, _Wanted? wanted}) {
    final now = _setup!;
    final printerId = before?.printer.id ?? wanted?.printer;
    final filamentId = before?.filament.id ?? wanted?.filament;
    final qualityId = before?.quality.id ?? wanted?.quality;
    if (printerId != now.printer.id || filamentId != now.filament.id) {
      _changed
        ..remove(SettingName.nozzle)
        ..remove(SettingName.bed);
    }
    if (printerId != now.printer.id || qualityId != now.quality.id) {
      _changed
        ..remove(SettingName.speed)
        ..remove(SettingName.layerHeight);
      _rung = 0;
    }
    // Also anything an older or newer app saved that this server does not have.
    _changed.removeWhere((name, value) => now.defaults.settings[name] == null || (now.defaults.settings[name] == value && !kLadderSettings.contains(name)));
  }

  /// What is likely to go wrong with what is on the screen, the worst first.
  List<PrintWarning> get warnings => _warningsFor(settings, supportsNeeded);

  List<PrintWarning> _warningsFor(Map<String, Object> settings, bool? supportsNeeded) {
    final setup = _setup;
    if (setup == null) return const [];
    return printWarnings(
      printer: setup.printer,
      filament: setup.filament,
      defaults: setup.defaults,
      settings: settings,
      parts: [for (final part in parts) (name: part.name, heightMm: part.topMm, narrowestMm: part.placement.foot.narrowest)],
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
    final now = (setup, _priority, locked);
    if (_ladderOf case (final before, final priority, final was)? when identical(before, setup) && priority == _priority && mapEquals(was, locked)) return _ladder;
    _ladderOf = now;
    return _ladder = printLadder(priority: _priority, nozzleMm: setup.printer.nozzleMm, defaults: setup.defaults, locked: locked);
  }

  (_Setup, PrintPriority, Map<String, Object>)? _ladderOf;
  List<LadderStop> _ladder = const [];

  /// The stop the slider is on: its own rung, or the one that rung has become one with. That is always the next one towards the profile.
  LadderStop? get _stop {
    final all = _stops;
    if (_rung <= 0) return all.where((s) => s.rung >= _rung).firstOrNull;
    return all.where((s) => s.rung <= _rung).lastOrNull;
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

  bool _cancelled = false;

  /// Takes over what has been sliced already, and says what should be sliced next. Called at every change of anything.
  void _lookAhead() {
    if (_disposed || _setup == null) return;
    if (slicing || dragging || saving || (_search?.running ?? false)) return _ahead.hold();
    _showWhatIsDone();
    final ready = stage == SlicerStage.ready && _wanted == null && parts.isNotEmpty && !opening && !tipping && misplaced.isEmpty && !_cancelled;
    final large = parts.any((p) => p.modelId == null && p.model.mesh.sourceTriangleCount > kMostSentUnasked);
    if (!slicesAhead || !ready || large) return _ahead.want(const []);
    final stops = _stops, at = stopIndex;
    // The one chosen, then its neighbours. A large part takes long: only the one chosen. The first slice tells.
    final order = [for (var i = 0; i < stops.length; i++) i]..sort((a, b) => (a - at).abs() != (b - at).abs() ? (a - at).abs() - (b - at).abs() : b - a);
    final wanted = _ahead.big ?? true ? [settings] : [for (final i in order) _settingsAt(stops[i])];
    _ahead.want([for (final settings in wanted) _sliceOf(settings)]);
  }

  void _showWhatIsDone() {
    final shown = _whatIsShown, done = _ahead[shown];
    if (done != null && _jobId != done.jobId) {
      result = done.result;
      _resultOf = shown;
      _jobId = done.jobId;
      sliceProblem = null;
      if (!supportsOn || done.result.supportsNeeded) {
        _supportsKnown = done.result.supportsNeeded;
        _supportsFor = _waysUp;
      }
    }
    _ahead.tidy(ground: _ground, shown: _resultOf);
  }

  SliceOf _sliceOf(Map<String, Object> settings) => SliceOf(
        what: _what(settings),
        ground: _ground,
        printer: _setup!.printer.id,
        filament: _setup!.filament.id,
        quality: _setup!.quality.id,
        settings: settings,
        // As they stand now: the part may be in the user's hand, and put back again, before the order is sent.
        items: [for (final part in parts) (part: part, rows: part.rows)],
      );

  // ---------------------------------------------------------------------------------------------- parts

  /// What is on the plate. One part for now; the plate, the order and the checks already take several.
  List<PlatePart> parts = const [];
  int _nextPart = 0;
  int _openTurn = 0;
  bool opening = false;

  /// Why the last file could not be opened.
  String? openProblem;

  /// Opens a model file and puts it in the middle of the plate, in place of the one there. [askUnit] is asked when its size looks wrong;
  /// null from it means "leave it". False when nothing was opened.
  Future<bool> openFile({
    required String path,
    required String name,
    required String extension,
    required Future<ModelUnit?> Function(LoadedModel model) askUnit,
  }) async {
    if (printer == null) return false;
    final turn = ++_openTurn;
    opening = true;
    openProblem = null;
    _notify();
    LoadedModel? model;
    try {
      if (!kSlicerFileTypes.contains(extension)) throw const FormatException('Choose an STL, OBJ, PLY, glTF or GLB file.');
      await MeshViewerPreferences.load(); // how many triangles this device can draw
      Future<LoadedModel> load(ModelUnit unit) async => _loader(
            path: path,
            name: name,
            extension: extension,
            unit: unit,
            folder: await _ourFolder(),
            maxDrawnTriangles: MeshViewerPreferences.maxTriangles,
          );
      final first = model = await load(usualUnit(extension));
      if (_overtaken(turn, model)) return false;
      if (sizeLooksWrong(model.size)) {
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
    for (final old in parts) {
      _discard(old.model);
    }
    parts = [
      PlatePart(id: _nextPart++, model: model, placement: Placement(tilt: kUpright, foot: model.foot, x: _rules!.bounds.centre.x, y: _rules!.bounds.centre.y)),
    ];
    _dragged = null;
    _undo.clear();
    _redo.clear();
    _tipTurn++;
    tipping = false;
    toolProblem = null;
    _selected = null;
    opening = false;
    _afterChange();
    return true;
  }

  void dropOpenProblem() {
    openProblem = null;
    _notify();
  }

  bool _overtaken(int turn, LoadedModel model) {
    if (!_disposed && turn == _openTurn) return false;
    _discard(model);
    return true;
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
    if (part?.id == _selected) return;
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
  final List<_Step> _undo = [], _redo = [];
  static const int _mostSteps = 200;

  /// The part being dragged, and where everything stood before.
  ({PlatePart part, Map<int, Placement> before})? _dragged;

  /// True while a large part's new footprint is being worked out.
  bool tipping = false;
  int _tipTurn = 0;

  bool get dragging => _dragged != null;
  bool get canMove => selected != null && !dragging && !tipping;
  bool get canUndo => _undo.isNotEmpty && !dragging && !tipping;
  bool get canRedo => _redo.isNotEmpty && !dragging && !tipping;

  Map<int, Placement> get _standing => {for (final part in parts) part.id: part.placement};

  void undo() {
    if (canUndo) _step(_undo, _redo);
  }

  void redo() {
    if (canRedo) _step(_redo, _undo);
  }

  void _step(List<_Step> from, List<_Step> to) {
    final step = from.removeLast();
    to.add((at: _standing, supports: step.supports == null ? null : setting(SettingName.supports)));
    for (final part in parts) {
      part.placement = step.at[part.id] ?? part.placement;
    }
    if (step.supports case final supports?) _put(SettingName.supports, supports);
    toolProblem = null;
    _afterChange();
  }

  void _remember(Map<int, Placement> before, {Object? supports}) {
    _undo.add((at: before, supports: supports));
    if (_undo.length > _mostSteps) _undo.removeAt(0);
    _redo.clear();
  }

  /// One undo step.
  void _place(PlatePart part, Placement to) {
    toolProblem = null;
    if (part.placement.sameAs(to)) return _notify();
    _remember(_standing);
    part.placement = to;
    _afterChange();
  }

  /// The part may be put a little off the plate, and is shown in red there, but not out of sight.
  Placement _inReach(Placement at) {
    final b = _rules!.bounds;
    return at.movedTo(at.x.clamp(b.minX - b.width / 2, b.maxX + b.width / 2), at.y.clamp(b.minY - b.depth / 2, b.maxY + b.depth / 2));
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
    if (dragging || tipping || !parts.contains(part)) return;
    _dragged = (part: part, before: _standing);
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
    final before = drag.before[drag.part.id]!;
    if (keep && !drag.part.placement.sameAs(before)) {
      _remember(drag.before);
      return _afterChange();
    }
    // Put back: nothing changed, so a running slice goes on, and what the last one said still stands.
    drag.part.placement = before;
    _check();
    _notify();
  }

  /// A quarter turn onto another side.
  Future<void> tip(TipWay way) => _tipTo((part) async => _tippedOver(part, way));

  FutureOr<Placement> _tippedOver(PlatePart part, TipWay way) {
    final tilt = tippedOver(part.placement, way);
    final foot = part.model.footprint(tilt);
    return foot is Future<Footprint> ? foot.then((f) => part.placement.tipped(tilt, f)) : part.placement.tipped(tilt, foot);
  }

  /// Puts the face that a ray meets on the plate. The ray is in plate millimetres. [toolProblem] says why when it cannot.
  Future<void> layOnFace(vm.Ray ray) async {
    final done = await _tipTo((part) async {
      final toModel = part.matrix.clone()..invert();
      final laid = await part.model.laidOn(part.placement.tilt, toModel.transformed3(ray.origin), toModel.rotated3(ray.direction));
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

  /// The parts that do not fit where they stand. Slice waits until there are none.
  List<PlatePart> get misplaced => [
        for (final part in parts)
          if (part.problem != null) part,
      ];

  /// [rough]: while a very large part is dragged, only by its outline.
  void _check({bool rough = false}) {
    final rules = _rules;
    if (rules == null) return;
    for (final part in parts) {
      final now = (part.placement, rules, rough);
      if (_checked[part.id] == now) continue;
      _checked[part.id] = now;
      _fixes.remove(part.id);
      part.problem = rules.problem(part.placement, rough ? null : part.model.mesh.positions);
    }
  }

  /// What each part was last checked as: a setting changed is no reason to go through its triangles again.
  final Map<int, (Placement, PlateRules, bool)> _checked = {};
  final Map<int, Object?> _fixes = {};

  /// Where the part would fit, or the ways to tip it that make it low enough, or null. Worked out once, when first asked for.
  Object? _fixFor(PlatePart part) => _fixes.putIfAbsent(part.id, () {
        final rules = _rules!, at = part.placement;
        if (part.problem != PlateProblem.tooTall) return rules.nearestFit(at);
        final ways = TipWay.values.where((way) => heightTipped(at, way) <= rules.printer.heightMm).toList();
        return ways.isEmpty ? null : ways;
      });

  bool canFix(PlatePart part) => part.problem != null && !dragging && !tipping && _fixFor(part) != null;

  /// Slides the part back on, turned if it has to be, or tips it over when it is too tall. One undo step.
  Future<void> fix(PlatePart part) async {
    if (!canFix(part)) return;
    final how = _fixFor(part);
    select(part);
    if (how is Placement) return _place(part, how);
    await _tipTo((part) async {
      Placement? first; // only which way up: its place may be out of date after the next wait
      for (final way in how as List<TipWay>) {
        final tipped = await _tippedOver(part, way);
        first ??= tipped;
        if (_rules!.problem(tipped, part.model.mesh.positions) == null) return tipped;
        if (_rules!.nearestFit(tipped) case final fits?) return fits;
      }
      return part.placement.tipped(first!.tilt, first.foot);
    });
  }

  // ---------------------------------------------------------------------------------------------- slicing

  SlicePhase phase = SlicePhase.idle;
  SliceResult? result;

  /// Why the last slice or save did not work. Goes when anything is changed.
  SlicerApiException? sliceProblem;

  /// Whether the part needs supports, as far as the last slice without them could tell. Null: not known.
  bool? get supportsNeeded => _supportsKnown != null && listEquals(_supportsFor, _waysUp) ? _supportsKnown : null;
  bool? _supportsKnown;

  /// The ways up that answer is for: moving a part or turning it on the plate does not change it.
  List<Footprint> _supportsFor = const [];
  List<Footprint> get _waysUp => [for (final part in parts) part.placement.foot];

  SliceRun? _run;

  /// The finished job that [result] is of.
  String? _jobId;
  String? _slicingWhat;
  String? _resultOf;

  bool get slicing => phase != SlicePhase.idle;
  bool get canSlice => stage == SlicerStage.ready && _wanted == null && parts.isNotEmpty && !slicing && !opening && !dragging && !tipping && misplaced.isEmpty;

  /// The result is of something else than what is on the screen now.
  bool get outOfDate => result != null && _resultOf != _whatIsShown;
  bool get canSave => result != null && !outOfDate && !slicing && _wanted == null && !opening && !saving;

  /// Everything the finished file depends on.
  String get _whatIsShown => _what(settings);
  String _what(Map<String, Object> settings) => '$_ground ${_written(settings, ladder: true)}';

  /// The same but for the settings the time slider moves.
  String get _ground => jsonEncode([
        _current?.printer,
        _current?.filament,
        _current?.quality,
        _written(settings, ladder: false),
        for (final part in parts) [part.id, part.rows],
      ]);

  /// 15 and 15.0 are the same.
  String _written(Map<String, Object> settings, {required bool ladder}) => jsonEncode([
        for (final name in settings.keys.toList()..sort())
          if (kLadderSettings.contains(name) == ladder) [name, switch (settings[name]) { final num n => n.toDouble(), final other => other }],
      ]);

  Future<void> slice() async {
    if (!canSlice) return;
    final order = _sliceOf(settings);
    _cancelled = false;
    // It may be on its way already, for the slider: then it is only hurried.
    final ahead = _ahead.take(order.what);
    final run = _run = ahead?.run ?? SliceRun();
    void follow(SlicePhase now) {
      if (run.stopped) return;
      phase = now;
      _notify();
    }

    _slicingWhat = order.what;
    _jobId = null;
    _resultOf = null;
    result = null;
    sliceProblem = null;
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
      sliceProblem = e;
      // It may still be running, if it was the connection that failed.
      _runner.forget(run.jobId);
      _cancelled = true;
    }
    phase = SlicePhase.idle;
    _notify();
  }

  /// Stops a slice, here and on the server.
  void cancel() {
    if (!slicing) return;
    _stopSlice();
    _cancelled = true;
    _notify();
  }

  void _stopSlice() {
    if (_run case final run? when slicing) _runner.stop(run);
    phase = SlicePhase.idle;
  }

  /// After any change to what would be printed: remembers it, and stops a slice of what it was before.
  void _afterChange() {
    sliceProblem = null;
    _cancelled = false;
    _check();
    if (slicing && _slicingWhat != _whatIsShown) _stopSlice();
    final now = _current;
    if (now != null) {
      unawaited(store.setChoice(SlicerChoice(printer: now.printer, filament: now.filament, quality: now.quality, changed: _changed, rung: _rung, matters: _priority.name)));
    }
    _notify();
  }

  // ---------------------------------------------------------------------------------------------- the best way up

  /// Whether this server can look for ways up at all.
  bool get offersWaysUp => _features.contains(kSendFeature);

  PlatePart? get _partToTurn => selected ?? (parts.length == 1 ? parts.single : null);

  /// Also for a part that does not fit where it stands: another way up may.
  bool get canFindWaysUp =>
      offersWaysUp && stage == SlicerStage.ready && _wanted == null && _partToTurn != null && !slicing && !opening && !dragging && !tipping && !saving;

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
      printer: setup.printer.id,
      filament: setup.filament.id,
      quality: setup.quality.id,
      settings: settings,
      now: part.problem == null ? part.placement : null,
      stand: (matrix) => _standAs(part, matrix),
      onOver: () => scheduleMicrotask(_notify), // not at once: what shows it is just being taken down
    );
  }

  /// The placement a matrix from the server gives, and before it the same where the part is now, if it fits there.
  Future<({Placement at, Placement? middle})> _standAs(PlatePart part, List<double> m) async {
    final tilt = [m[0], m[1], m[2], m[4], m[5], m[6], m[8], m[9], m[10]];
    final foot = await part.model.footprint(tilt);
    final here = Placement(tilt: tilt, foot: foot, x: part.placement.x, y: part.placement.y);
    final middle = here.movedTo(m[3] + foot.middle.x, m[7] + foot.middle.y);
    if (_rules!.problem(here, part.model.mesh.positions) != null) return (at: middle, middle: null);
    // The middle is no second chance when the part is there already, or when another part may be.
    final another = (middle.x - here.x).abs() > 1 || (middle.y - here.y).abs() > 1;
    return (at: here, middle: another && parts.length == 1 ? middle : null);
  }

  /// Stands the part as [way] has it, with supports on or off as it was sliced: one undo step for both. Its result is then the result on
  /// the screen, unless something else is not as it was.
  void chooseWayUp(WaysUpSearch search, WayUp way) {
    final part = search.part, done = way.result;
    if (done == null || !parts.contains(part) || slicing || dragging || tipping || saving) return;
    final before = _standing, supportsBefore = setting(SettingName.supports), supports = way.supports ? 'on' : 'off';
    if (!part.placement.sameAs(way.placement) || supportsBefore != supports) {
      _remember(before, supports: supportsBefore);
      part.placement = way.placement;
      _put(SettingName.supports, supports);
    }
    if (parts.length == 1) {
      _supportsKnown = way.supports;
      _supportsFor = _waysUp;
      if (_current == (printer: search.printer, filament: search.filament, quality: search.quality) && mapEquals(settings, search.settingsOf(way))) {
        if (search.takeJob(way) case final job?) _ahead.keep(_sliceOf(settings), done, job);
        _showWhatIsDone();
      }
    }
    toolProblem = null;
    _afterChange();
  }

  // ---------------------------------------------------------------------------------------------- the file, and its cost

  bool saving = false;

  String get fileName => gcodeFileName(parts.isEmpty ? '' : parts.first.name);

  /// Fetches the finished file. Null when it did not arrive ([sliceProblem] says why) or when something was changed meanwhile.
  Future<File?> fetchFile() async {
    final job = _jobId, done = result;
    if (!canSave || job == null || done == null) return null;
    final what = _resultOf;
    saving = true;
    sliceProblem = null;
    _notify();
    File? file;
    try {
      file = File('${(await _ourFolder()).path}${Platform.pathSeparator}$fileName');
      await api.fetchGcode(job, file, expectedBytes: done.gcodeBytes);
    } on SlicerApiException catch (e) {
      file = null;
      if (job == _jobId) {
        sliceProblem = e;
        // The server keeps a file for a while only. Slice is then the way on, not Save.
        if (e.code == 'unknown_job') {
          if (what != null) _ahead.lose(what);
          result = null;
          _resultOf = null;
          _jobId = null;
        }
      }
    } on FileSystemException catch (e) {
      file = null;
      sliceProblem = SlicerApiException('disk', message: "This device couldn't keep the file: ${e.osError?.message ?? e.message}.");
    }
    saving = false;
    _notify();
    return _disposed || job != _jobId || what != _whatIsShown ? null : file;
  }

  /// Whether this is the first file for this printer and filament: worth staying to watch.
  bool get firstPrint => _setup != null && !store.usedBefore(printer!.id, filament!.id);

  /// What a file is for, taken before the save dialog opens: the choices can change behind it.
  ({String printer, String filament, double seconds, bool first})? get fileFacts {
    final setup = _setup, done = result;
    return setup == null || done == null ? null : (printer: setup.printer.id, filament: setup.filament.id, seconds: done.seconds, first: firstPrint);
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

  // ----------------------------------------------------------------------------------------------

  void _notify() {
    if (_disposed) return;
    _lookAhead();
    notifyListeners();
  }

  Future<void> _hangUp() async {
    Future<void> clear() async => _folder?.then((f) => f.delete(recursive: true)).then((_) {}, onError: (_) {});
    // At once, since the app may be closed next; and again at the end, for what was still being written or read.
    await clear();
    await _runner.settled();
    api.close();
    await clear();
  }

  @override
  void dispose() {
    _stopSlice();
    _search?.stop();
    _ahead.close();
    _disposed = true;
    unawaited(_hangUp());
    super.dispose();
  }
}
