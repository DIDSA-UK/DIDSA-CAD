/// The Slicer: open a model, see it on the printer's plate, slice it on the server or, without one, in the app, and save the print file.
///
/// Phone: printer and filament on top, the plate in the middle, settings and the result below. PC: parts on the left, the plate in the
/// middle, everything else on the right (`docs/slicer-ux/`).
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../home/home_theme.dart' show pushHomeRoute;
import '../home/server_screen.dart';
import '../layout/layout_mode.dart';
import 'about_screen.dart';
import 'ai_answer.dart' show AiJob;
import 'ai_ask_screen.dart';
import 'all_settings_screen.dart';
import 'copies_panel.dart';
import 'design_link.dart';
import 'file_solids_dialog.dart';
import 'incoming.dart';
import 'layer_controls.dart';
import 'layer_view.dart';
import 'my_profiles.dart';
import 'my_profiles_screen.dart';
import 'offline/offline_api.dart';
import 'offline/offline_profiles.dart' show kNotYetPrinted;
import 'part_placement.dart';
import 'parts_list.dart';
import 'plate_geometry.dart';
import 'plate_layout.dart' show kLargestScale, kSmallestScale;
import 'plate_view.dart';
import 'print_warnings.dart';
import 'recent_prints.dart';
import 'saved_prints.dart';
import 'setting_editors.dart';
import 'slicer_api.dart';
import 'slicer_controller.dart';
import 'slicer_files.dart';
import 'slicer_format.dart';
import 'slicer_part.dart';
import 'slicer_pickers.dart';
import 'slicer_widgets.dart';
import 'time_slider.dart';
import 'warning_widgets.dart';
import 'ways_up_sheet.dart';

class SlicerScreen extends StatefulWidget {
  const SlicerScreen({super.key, this.incoming, this.httpClient, this.controller, this.pickModel, this.pickMore, this.pickProfile, this.saveFile, this.shareFile, this.ai = const AiDoors(), this.now = DateTime.now});

  /// What another screen sends here, to be put on the plate once there is one.
  final SlicerIncoming? incoming;

  /// Overridable for tests: the network, the state, the system's file dialogs and the clock.
  final http.Client? httpClient;
  final SlicerController? controller;
  final Future<PickedModel?> Function()? pickModel;
  final Future<List<PickedModel>?> Function()? pickMore;
  final Future<String?> Function()? pickProfile;
  final Future<SaveOutcome> Function(File file, String name)? saveFile;
  final Future<SaveOutcome> Function(File file, String name)? shareFile;
  final AiDoors ai;
  final DateTime Function() now;

  @override
  State<SlicerScreen> createState() => _SlicerScreenState();
}

class _SlicerScreenState extends State<SlicerScreen> with WidgetsBindingObserver {
  late final SlicerController _slicer = widget.controller ?? SlicerController(api: SlicerApi(httpClient: widget.httpClient), offlineApi: OfflineSlicerApi(), prints: PrintStore.shared);
  late SlicerIncoming? _incoming = widget.incoming;
  final GlobalKey<PlateViewState> _plate = GlobalKey<PlateViewState>();

  /// Runs for a moment after Slice: Cancel appears in its place, and the second half of a double tap must not land on it.
  Timer? _justSliced;

  /// Runs for a moment after Save has taken the place of Slice by itself: a tap meant for Slice must not land on it.
  Timer? _justDone;
  ({bool save, bool slicing, Map<String, Object> settings})? _before;

  void _watchButton() {
    final before = _before, now = _before = (save: _slicer.result != null && !_slicer.outOfDate, slicing: _slicer.slicing, settings: _slicer.settings);
    if (before == null || before.save || before.slicing || !now.save || !mapEquals(before.settings, now.settings)) return;
    _justDone?.cancel();
    _justDone = Timer(const Duration(milliseconds: 600), () {});
  }

  /// As of this build.
  List<PrintWarning> _warnings = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _slicer.addListener(_watchButton);
    unawaited(_start());
  }

  /// Back in the app: the design may have been changed elsewhere meanwhile.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_slicer.checkDesign(unlessJustNow: true));
  }

  Future<void> _start() async {
    await _slicer.start();
    await _afterStart();
  }

  Future<void> _afterStart() async {
    await _takeIncoming();
    // Last, since the server does one thing at a time.
    if (mounted) await _slicer.checkDesign();
  }

  @override
  void dispose() {
    _justSliced?.cancel();
    _justDone?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _slicer.removeListener(_watchButton);
    if (widget.controller == null) _slicer.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------------------------- what the buttons do

  /// Puts what was sent here on the plate, once.
  Future<void> _takeIncoming() async {
    final sent = _incoming;
    if (sent == null || !mounted || _slicer.stage != SlicerStage.ready) return;
    if (sent is IncomingBodies && (_slicer.offline != null || _slicer.onDevice)) return _say('What you sent is put on the plate once the server can be reached.');
    _incoming = null;
    String? problem;
    while (_slicer.hasParts) {
      final where = await _askWhere(problem);
      if (where == null || !mounted) return;
      if (where == _Where.newPlate) _slicer.addPlate();
      if (where != _Where.newPrint || await _slicer.newPrint()) break;
      if (!mounted) return;
      problem = _slicer.keepProblem ?? 'The plate is still busy. Try again in a moment.';
    }
    if (!mounted) return;
    switch (sent) {
      case IncomingBodies():
        await _slicer.addFromDesign(sent.design, sent.bodies, placeAs: sent.placeAs);
      case IncomingFile():
        await _slicer.openFile(path: sent.path, name: sent.name, extension: sent.extension, unit: sent.unit, pose: sent.pose, askUnit: _askUnit, askSolids: _askSolids, askMissing: _askMissing);
    }
  }

  Future<_Where?> _askWhere(String? problem) {
    final parts = _slicer.partsInAll;
    Widget line(BuildContext context, _Where where, String title, String help) => SimpleDialogOption(
          key: ValueKey('send-${where.name}'),
          onPressed: () => Navigator.of(context).pop(where),
          child: ListTile(contentPadding: EdgeInsets.zero, title: Text(title), subtitle: Text(help)),
        );
    return showDialog<_Where>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Where should it go?'),
        children: [
          if (problem != null) Padding(padding: const EdgeInsets.fromLTRB(24, 0, 24, 8), child: Text(problem, key: const ValueKey('send-where-problem'), style: TextStyle(color: Theme.of(context).colorScheme.error))),
          line(context, _Where.thisPlate, 'Add to this plate', parts == 1 ? 'Beside the part that is there.' : 'Beside the parts that are there.'),
          line(context, _Where.newPlate, 'Start a new plate', 'A second plate in the same print, sliced and saved by itself.'),
          if (_slicer.prints != null) line(context, _Where.newPrint, 'Start a new print', 'What is there now stays under Recent prints.'),
        ],
      ),
    );
  }

  Future<void> _showRecent() async {
    await showRecentPrints(context, _slicer, now: widget.now);
    // The print opened may be what a file sent here was waiting for: until then there was no printer.
    if (_incoming is IncomingFile) await _takeIncoming();
  }

  Future<void> _openPart() async {
    final PickedModel? picked;
    try {
      picked = await (widget.pickModel ?? pickModelFile)();
    } catch (error) {
      _say("Couldn't open that file: $error");
      return;
    }
    if (picked == null || !mounted) return;
    await _slicer.openFile(path: picked.path, name: picked.name, extension: picked.extension, askUnit: _askUnit, askSolids: _askSolids, askMissing: _askMissing);
  }

  Future<SolidChoice?> _askSolids(FileSolids found) async => mounted ? showSolidsDialog(context, found, canJoin: _slicer.joinsFiles) : null;

  Future<List<PickedModel>?> _askMissing(List<String> missing) async => mounted ? showMissingFilesDialog(context, missing, widget.pickMore ?? pickMoreFiles) : null;

  Future<ModelUnit?> _askUnit(LoadedModel model) async {
    if (!mounted) return null;
    return showDialog<ModelUnit>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('What size is this part?'),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text('Read the usual way, ${model.name} comes out as ${formatSize(model.size)}. Choose the size it should be.'),
          ),
          for (final unit in ModelUnit.values)
            SimpleDialogOption(
              key: ValueKey('unit-${unit.name}'),
              onPressed: () => Navigator.of(context).pop(unit),
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(unit.label),
                subtitle: Text(formatSize(model.size * (unit.mm / model.unit.mm))),
              ),
            ),
        ],
      ),
    );
  }

  /// Says so when there is no server to ask for others.
  bool _noChoice() {
    if (_slicer.offline == null) return false;
    _say(_slicer.onDevice ? 'Choose a printer first.' : 'Connect the server to choose another.');
    return true;
  }

  Future<void> _pickPrinter() async {
    if (_slicer.printers.isEmpty && _noChoice()) return;
    final id = await pickPrinter(context, printers: _slicer.printers, mine: _slicer.onDevice ? _slicer.myPrintersHere : _slicer.takesOwn ? _slicer.myPrinters : const [], chosen: _slicer.printer?.id, offersOwn: _slicer.takesOwn);
    if (id == null || !mounted) return;
    if (id == kOpenMine) return _showMine(printers: true);
    await _usePrinter(id);
  }

  Future<void> _usePrinter(String id) async {
    final offline = _slicer.offline != null || _slicer.stage != SlicerStage.ready;
    if (_slicer.onDevice && offline && !await _agreesToLose(id)) return;
    _slicer.stage == SlicerStage.ready ? await _slicer.choosePrinter(id) : await _slicer.start(printer: id, device: true);
    // What was sent has waited for the server.
    if (offline && mounted && _slicer.offline == null) await _afterStart();
  }

  /// From the server's printer to one of the app's own: some of what was set by hand may have no place there. Nothing goes without a yes.
  Future<bool> _agreesToLose(String printer) async {
    final Map<String, String> lost;
    try {
      lost = await _slicer.lostWith(printer);
    } on SlicerApiException catch (e) {
      _say(e.message);
      return false;
    }
    if (lost.isEmpty) return true;
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            key: const ValueKey('ask-reset'),
            title: const Text('Reset these settings?'),
            scrollable: true,
            content: dialogBody(
              children: [
                const Text('You set these. With the offline slicer and this printer they change:'),
                for (final MapEntry(key: label, value: instead) in lost.entries) Padding(padding: const EdgeInsets.only(top: 8), child: Text('$label. $instead')),
              ],
            ),
            actions: [
              TextButton(key: const ValueKey('keep-settings'), onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
              FilledButton(key: const ValueKey('reset-settings'), onPressed: () => Navigator.of(context).pop(true), child: const Text('Reset them')),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _pickFilament() async {
    if (_noChoice()) return;
    final id = await pickFilament(context, filaments: _slicer.filaments, chosen: _slicer.filament?.id, offersOwn: _slicer.takesOwn);
    if (id == kOpenMine) return _showMine(printers: false);
    if (id != null) await _slicer.chooseFilament(id);
  }

  Future<void> _showMine({required bool printers}) async {
    if (!mounted) return;
    final MyProfile? one = await pushHomeRoute<MyProfile>(context, (_) => MyProfilesScreen(slicer: _slicer, printers: printers, saveFile: widget.saveFile, pickText: widget.pickProfile, ai: widget.ai));
    switch (one) {
      case MyPrinter():
        if (mounted) await _usePrinter(one.id);
      case MyFilament():
        await _slicer.chooseFilament(one.id);
      case null:
    }
  }

  void _slice() {
    _justSliced?.cancel();
    _justSliced = Timer(const Duration(milliseconds: 500), () {});
    unawaited(_slicer.slice());
  }

  void _cancelSlice() {
    if (!(_justSliced?.isActive ?? false)) _slicer.cancel();
  }

  Future<void> _typePlace({required bool alongX}) async {
    final part = _slicer.selected;
    if (part == null) return;
    final b = PlateBounds.of(_slicer.printer!.outline);
    final (low, high, middle) = alongX ? (b.minX, b.maxX, b.centre.x) : (b.minY, b.maxY, b.centre.y);
    final typed = await _typeNumber(
      title: alongX ? 'X, left to right' : 'Y, front to back',
      unit: 'mm',
      help: "Where the part's middle goes. The middle of the plate is ${formatNumber(middle)}.",
      value: alongX ? part.placement.x : part.placement.y,
      check: (v) => v < low || v > high ? 'Choose from ${formatNumber(low)} to ${formatNumber(high)} mm.' : null,
    );
    if (typed != null && _slicer.selected == part) alongX ? _slicer.moveTo(x: typed) : _slicer.moveTo(y: typed);
  }

  Future<void> _typeAngle() async {
    final part = _slicer.selected;
    if (part == null) return;
    final typed = await _typeNumber(
      title: 'Angle',
      unit: '°',
      help: 'How far the part is turned, seen from above. More turns it anticlockwise.',
      value: part.placement.turn,
      check: (v) => v.abs() > 360 ? 'Choose from -360 to 360°.' : null,
    );
    if (typed != null && _slicer.selected == part) _slicer.turnTo(typed);
  }

  /// The part's own width, depth and height, however it is turned on the plate.
  List<double> _sidesOf(PlatePart part) {
    final box = part.placement.foot.bounds;
    return [box.width, box.depth, part.topMm];
  }

  String? _sizeNote(PlatePart part) {
    final scale = part.placement.scale, copies = _slicer.linkedTo(part).length;
    final notes = [
      if (scale != 1) '${formatNumber(scale * 100, decimals: 1)}% of ${part.source == null ? 'the original' : 'the design'}. Holes and fits will change.',
      if (part.placement.mirrored) 'Mirrored.',
      if (copies > 0) copies == 1 ? 'Its copy changes with it.' : 'Its $copies copies change with it.',
    ];
    return notes.isEmpty ? null : notes.join(' ');
  }

  Future<void> _typePercent() async {
    final part = _slicer.selected;
    if (part == null) return;
    final typed = await _typeNumber(
      title: 'Size',
      unit: '%',
      help: '100% is as the ${part.source == null ? 'file' : 'design'} has it. All sides change together.',
      value: part.placement.scale * 100,
      signed: false,
      check: (v) => v < kSmallestScale * 100 || v > kLargestScale * 100 ? 'Choose from ${formatNumber(kSmallestScale * 100)} to ${formatNumber(kLargestScale * 100)}%.' : null,
    );
    // As it was shown: nothing was typed.
    if (typed != null && _slicer.selected == part && formatNumber(typed) != formatNumber(part.placement.scale * 100)) _slicer.resizeTo(typed / 100);
  }

  Future<void> _typeSide(int side, String label) async {
    final part = _slicer.selected;
    if (part == null) return;
    final now = _sidesOf(part)[side], scale = part.placement.scale;
    if (now <= 0) return;
    final typed = await _typeNumber(
      title: label,
      unit: 'mm',
      help: 'All sides change together, so the part keeps its shape.',
      value: now,
      signed: false,
      check: (v) {
        final low = now / scale * kSmallestScale, high = now / scale * kLargestScale;
        return v < low || v > high ? 'Choose from ${formatNumber(low)} to ${formatNumber(high)} mm.' : null;
      },
      note: (v) => '${formatNumber(v / now * scale * 100, decimals: 1)}% of ${part.source == null ? 'the original' : 'the design'}.',
    );
    // As it was shown: nothing was typed.
    if (typed != null && _slicer.selected == part && formatNumber(typed) != formatNumber(now)) _slicer.resizeTo(typed / now * scale);
  }

  /// One plate at a time, unless there are more: then it asks.
  Future<void> _arrange() async {
    var all = false;
    if (_slicer.plates.length > 1) {
      final answer = await showDialog<bool>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('Arrange'),
          children: [
            SimpleDialogOption(key: const ValueKey('arrange-one'), onPressed: () => Navigator.of(context).pop(false), child: Text('Only plate ${_slicer.numberOf(_slicer.plate)}')),
            SimpleDialogOption(key: const ValueKey('arrange-all'), onPressed: () => Navigator.of(context).pop(true), child: const Text('All plates together')),
          ],
        ),
      );
      if (answer == null || !mounted) return;
      all = answer;
    }
    await _slicer.arrange(all: all);
  }

  Future<double?> _typeNumber({required String title, required String unit, required String help, required double value, required String? Function(double) check, String? Function(double)? note, bool signed = true}) async {
    final answer = await editNumber(context, title: title, unit: unit, help: help, value: value, usual: null, changed: false, check: check, note: note, signed: signed);
    return answer?.value as double?;
  }

  Future<void> _setPrice() async {
    final filament = _slicer.filament;
    if (filament == null) return;
    final answer = await askPrice(context, filament: filament.name, price: _slicer.pricePerKg, currency: _slicer.store.currency);
    if (answer != null) await _slicer.setPrice(answer.price, currency: answer.currency);
  }

  Future<void> _keep(Future<SaveOutcome> Function(File, String) how) async {
    if (_justDone?.isActive ?? false) return;
    final red = [for (final w in _slicer.warnings) if (w.level == WarningLevel.red) w];
    if (red.isNotEmpty && !await askPrintAnyway(context, red)) return;
    if (!mounted) return;
    final name = _slicer.fileName;
    final file = await _slicer.fetchFile();
    // Now, not after the dialog: a PC's save dialog leaves the app usable behind it.
    final facts = _slicer.fileFacts;
    if (file == null || facts == null) return;
    final SaveOutcome outcome;
    try {
      outcome = await how(file, name);
    } catch (error) {
      _say("Couldn't save the file: $error");
      return;
    }
    if (outcome == SaveOutcome.cancelled || !mounted) return;
    if (outcome != SaveOutcome.offered) await _slicer.noteSaved(printer: facts.printer, filament: facts.filament);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        key: const ValueKey('after-save'),
        title: Text(switch (outcome) { SaveOutcome.saved => 'Saved', SaveOutcome.shared => 'Shared', _ => 'Your print file' }),
        scrollable: true,
        content: dialogBody(
          children: [
            Text(name, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            _FinishTime(seconds: facts.seconds, now: widget.now, withDuration: true),
            const SizedBox(height: 8),
            const Text("Go by this time. The time left on a printer's own screen can be far out."),
            // Every time, until the owner has printed with the offline profiles.
            if (facts.first || facts.notes.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                '${facts.notes.contains('$kNotYetPrinted.') ? '$kNotYetPrinted.' : 'This is your first file for this printer and filament.'} Stay with the print for the first few layers, and stop it if anything looks wrong.',
                key: const ValueKey('first-print'),
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ],
          ],
        ),
        actions: [FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('OK'))],
      ),
    );
  }

  void _say(String text) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _openServer() async {
    await pushHomeRoute<bool>(context, (_) => ServerScreen(httpClient: widget.httpClient, note: _slicer.onDevice || _slicer.offersDevice ? 'Connect a server to use the full slicer.' : 'Connect a server to use the slicer.'));
    if (mounted) await _tryServer();
  }

  /// Never takes what was sliced here, or is being sliced: then it only says that the server is back.
  Future<void> _tryServer() async {
    await _slicer.lookForServer();
    await _afterStart();
  }

  Future<void> _useDevice() async {
    await _slicer.useDevice();
    await _afterStart();
  }

  void _openAbout() => unawaited(pushHomeRoute<void>(context, (_) => AboutCreditsScreen(info: _slicer.onDevice ? null : _slicer.info, httpClient: widget.httpClient)));

  // ---------------------------------------------------------------------------------------------- the screen

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _slicer,
      builder: (context, _) {
        _warnings = _slicer.warnings;
        final desktop = LayoutModeScope.isDesktop(context);
        final ready = _slicer.stage == SlicerStage.ready;
        final canOpen = ready && !_slicer.opening;
        final layers = ready ? _slicer.layers : null;
        final screen = Scaffold(
          appBar: AppBar(
            toolbarHeight: 48,
            automaticallyImplyLeading: layers == null,
            titleSpacing: layers == null ? null : 4,
            title: layers == null
                ? Text(_slicer.stage == SlicerStage.loading || (!ready && !_slicer.onDevice) ? 'Slicer' : _slicer.onDevice ? 'Offline slicer' : 'Full slicer', key: const ValueKey('which-slicer'))
                : Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(key: const ValueKey('back-to-plate'), onPressed: _slicer.hideLayers, icon: const Icon(Icons.arrow_back), label: const Text('Back to plate')),
                  ),
            actions: [
              if (layers != null)
                IconButton(key: const ValueKey('fit'), tooltip: 'Fit', onPressed: () => _plate.currentState?.fit(), icon: const Icon(Icons.fullscreen)),
              if (layers == null && _slicer.prints != null && _slicer.stage != SlicerStage.loading)
                if (desktop)
                  TextButton.icon(key: const ValueKey('recent'), onPressed: _showRecent, icon: const Icon(Icons.history), label: const Text('Recent prints'))
                else
                  IconButton(key: const ValueKey('recent'), tooltip: 'Recent prints', onPressed: _showRecent, icon: const Icon(Icons.history)),
              if (ready && layers == null) ...[
                if (desktop)
                  TextButton.icon(key: const ValueKey('open-part'), onPressed: canOpen ? _openPart : null, icon: const Icon(Icons.add), label: Text(_openLabel))
                else
                  IconButton(key: const ValueKey('open-part'), tooltip: _openLabel, onPressed: canOpen ? _openPart : null, icon: const Icon(Icons.add)),
                if (desktop)
                  TextButton.icon(key: const ValueKey('fit'), onPressed: () => _plate.currentState?.fit(), icon: const Icon(Icons.fullscreen), label: const Text('Fit'))
                else
                  IconButton(key: const ValueKey('fit'), tooltip: 'Fit', onPressed: () => _plate.currentState?.fit(), icon: const Icon(Icons.fullscreen)),
              ],
              const SizedBox(width: 4),
            ],
          ),
          body: SafeArea(
            child: switch (_slicer.stage) {
              SlicerStage.loading => const Center(child: CircularProgressIndicator()),
              SlicerStage.unavailable => _unavailable(context),
              SlicerStage.ready => LayoutBuilder(
                  builder: (context, box) {
                    if (layers != null) return _layersBody(context, box, layers);
                    if (desktop) return _withKeys(_wide(context, box, partsList: true));
                    // A phone on its side has no height for a plate above a panel.
                    return box.maxWidth > box.maxHeight && box.maxHeight < 520 ? _wide(context, box, partsList: false) : _tall(context, box);
                  },
                ),
            },
          ),
        );
        // The back button and gesture go to the plate first.
        return PopScope(
          canPop: layers == null,
          onPopInvokedWithResult: (popped, _) {
            if (!popped) _slicer.hideLayers();
          },
          child: screen,
        );
      },
    );
  }

  /// The plate with the print's layers on it and a slider down the side. The legend is over the plate and Save below it; on a wide screen
  /// both are beside it.
  Widget _layersBody(BuildContext context, BoxConstraints box, LayerView view) {
    final cramped = _cramped(context, box);
    final beside = LayoutModeScope.isDesktop(context) || (box.maxWidth > box.maxHeight && box.maxHeight < 520);
    final keys = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.arrowUp): () => view.step(1),
      const SingleActivator(LogicalKeyboardKey.arrowDown): () => view.step(-1),
      const SingleActivator(LogicalKeyboardKey.escape): _slicer.hideLayers,
    };
    // A save that did not work: the messages under the settings are not on the screen.
    List<Widget> problems() => [
          if (_slicer.sliceProblem case final problem? when view.problem == null)
            Padding(padding: const EdgeInsets.fromLTRB(12, 8, 12, 0), child: SlicerMessage(key: const ValueKey('slice-problem'), bad: true, text: problem.message)),
        ];
    Widget plate() => LayoutBuilder(
          builder: (context, area) => Stack(
            fit: StackFit.expand,
            children: [
              PlateView(key: _plate, slicer: _slicer, layers: view),
              if (view.data != null) ...[
                if (!beside)
                  Positioned(
                    left: 8,
                    right: 76,
                    top: 8,
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: ConstrainedBox(constraints: BoxConstraints(maxHeight: area.maxHeight * 0.4), child: LayerLegend(view: view)),
                    ),
                  ),
                Positioned(right: 4, top: 8, bottom: 8, width: 64, child: LayerSlider(view: view)),
              ] else
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: view.problem == null
                        ? const Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              CircularProgressIndicator(),
                              SizedBox(height: 12),
                              Text('Reading the layers…', key: ValueKey('reading-layers'), style: TextStyle(color: Colors.white)),
                            ],
                          )
                        : Text(view.problem!, key: const ValueKey('layers-problem'), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
                  ),
                ),
            ],
          ),
        );
    return CallbackShortcuts(
      bindings: keys,
      child: Focus(
        autofocus: true,
        child: ListenableBuilder(
          listenable: view,
          builder: (context, _) => KeyedSubtree(
            key: const ValueKey('layer-preview'),
            child: beside
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: plate()),
                      Container(
                        width: math.min(320, box.maxWidth * 0.45),
                        decoration: BoxDecoration(border: Border(left: BorderSide(color: Theme.of(context).dividerColor))),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: Align(
                                alignment: Alignment.topLeft,
                                child: view.data == null ? null : Padding(padding: const EdgeInsets.all(8), child: LayerLegend(view: view)),
                              ),
                            ),
                            ...problems(),
                            _resultBar(context, box.maxHeight * 0.3, cramped: cramped),
                          ],
                        ),
                      ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [Expanded(child: plate()), ...problems(), _resultBar(context, box.maxHeight * 0.3, cramped: cramped)],
                  ),
          ),
        ),
      ),
    );
  }

  String get _openLabel => _slicer.hasParts ? 'Add part' : 'Open a part';

  Widget _unavailable(BuildContext context) {
    final problem = _slicer.setupProblem, device = _slicer.onDevice;
    final needsServer = const {kNoServer, kNoSlicer, kKeyRefused, 'not_installed'}.contains(problem?.code);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            key: const ValueKey('slicer-unavailable'),
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(device ? Icons.print_outlined : Icons.cloud_off_outlined, size: 40, color: Theme.of(context).colorScheme.primary),
              const SizedBox(height: 16),
              Text(device ? 'Choose a printer' : needsServer ? 'The slicer needs a server' : "The slicer isn't available", style: Theme.of(context).textTheme.titleLarge, textAlign: TextAlign.center),
              const SizedBox(height: 8),
              Text([if (device) _slicer.serverProblem?.message, problem?.message].nonNulls.join('\n\n'), textAlign: TextAlign.center),
              const SizedBox(height: 20),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  if (device) FilledButton(key: const ValueKey('slicer-choose'), onPressed: _pickPrinter, child: const Text('Choose a printer')),
                  device
                      ? OutlinedButton(key: const ValueKey('slicer-server'), onPressed: _openServer, child: const Text('Server settings'))
                      : FilledButton(key: const ValueKey('slicer-server'), onPressed: _openServer, child: const Text('Server settings')),
                  if (_slicer.offersDevice) OutlinedButton(key: const ValueKey('use-offline'), onPressed: _useDevice, child: const Text('Use the offline slicer')),
                  if (problem?.code != kNoServer && _slicer.serverProblem?.code != kNoServer) OutlinedButton(key: const ValueKey('slicer-retry'), onPressed: _start, child: const Text('Try again')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Too little height, or text too large, to keep the printer and filament in sight: they scroll with the settings instead.
  bool _cramped(BuildContext context, BoxConstraints box) => box.maxHeight / (MediaQuery.textScalerOf(context).scale(14) / 14) < 480;

  Widget _tall(BuildContext context, BoxConstraints box) {
    final cramped = _cramped(context, box);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!cramped) Padding(padding: const EdgeInsets.fromLTRB(12, 4, 12, 8), child: _cardsBeside()),
        Expanded(child: _plateArea(context)),
        ConstrainedBox(
          // The plate keeps at least a third of the screen; a longer panel scrolls.
          constraints: BoxConstraints(maxHeight: box.maxHeight * 0.55),
          child: Steady(hold: _slicer.dragging, child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (cramped) ...[_cardsBeside(), const SizedBox(height: 8)],
                      if (_slicer.selected != null) _partPanel(context, cramped: cramped) else _panel(context),
                    ],
                  ),
                ),
              ),
              _resultBar(context, box.maxHeight * 0.3, cramped: cramped),
            ],
          )),
        ),
      ],
    );
  }

  Widget _wide(BuildContext context, BoxConstraints box, {required bool partsList}) {
    final line = BorderSide(color: Theme.of(context).dividerColor);
    final cramped = _cramped(context, box);
    final cards = partsList ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [_printerCard(), const SizedBox(height: 8), _filamentCard()]) : _cardsBeside();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (partsList) Container(width: 220, decoration: BoxDecoration(border: Border(right: line)), child: PartsList(slicer: _slicer, onArrange: _arrange)),
        Expanded(
          child: partsList
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_slicer.hasParts) Steady(hold: _slicer.dragging, child: _toolBar(context, box.maxHeight * 0.4)),
                    Expanded(child: _plateArea(context, undo: false)),
                  ],
                )
              : _plateArea(context),
        ),
        Container(
          width: 320,
          decoration: BoxDecoration(border: Border(left: line)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!cramped) Padding(padding: const EdgeInsets.fromLTRB(12, 12, 12, 0), child: cards),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (cramped) ...[cards, const SizedBox(height: 8)],
                      // On a PC the settings stay: the part's tools are above the plate.
                      if (!partsList && _slicer.selected != null) _partPanel(context, cramped: cramped) else _panel(context),
                    ],
                  ),
                ),
              ),
              _resultBar(context, box.maxHeight * 0.4, cramped: cramped),
            ],
          ),
        ),
      ],
    );
  }

  Widget _cardsBeside() => IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [Expanded(child: _printerCard()), const SizedBox(width: 8), Expanded(child: _filamentCard())],
        ),
      );

  Widget _printerCard() {
    final printer = _slicer.printer!;
    final notes = [if (printer.own != null) 'Yours', if (printer.own != null || !isTestedPrinter(printer.name)) kNotTested, if (!_slicer.printerFullyCheckable) kNotCheckable];
    return SlicerChoice(
      key: const ValueKey('choose-printer'),
      label: 'Printer · ${formatNumber(printer.nozzleMm)} mm nozzle',
      value: printerDisplayName(printer.name),
      note: notes.isEmpty ? null : notes.join('. '),
      onTap: _pickPrinter,
    );
  }

  Widget _filamentCard() => SlicerChoice(
        key: const ValueKey('choose-filament'),
        label: 'Filament',
        value: _slicer.filament!.name,
        level: _levelOf(kFilamentCause),
        onTap: _pickFilament,
      );

  Widget _plateArea(BuildContext context, {bool undo = true}) {
    final busy = _slicer.opening || _slicer.settingUp || _slicer.tipping || _slicer.updating || _slicer.arranging;
    return Stack(
      fit: StackFit.expand,
      children: [
        PlateView(key: _plate, slicer: _slicer),
        if (_slicer.parts.isEmpty && !_slicer.opening)
          Center(
            child: FilledButton.icon(
              key: const ValueKey('open-first-part'),
              onPressed: _openPart,
              icon: const Icon(Icons.folder_open),
              label: Text(_slicer.hasParts ? 'Add a part to this plate' : 'Open a part to print'),
            ),
          ),
        Positioned(
          left: 0,
          right: 0,
          top: 0,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy) const LinearProgressIndicator(key: ValueKey('slicer-busy')),
              if (_slicer.plates.length > 1) PlateTabs(slicer: _slicer),
              if (_slicer.openingOnServer ?? (_slicer.updateCanStop ? 'Updating…' : null) case final what?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                  child: ActionChip(
                    key: const ValueKey('cancel-opening'),
                    avatar: const Icon(Icons.close, size: 18),
                    label: Text('$what Cancel', overflow: TextOverflow.ellipsis),
                    onPressed: _slicer.cancelOpening,
                  ),
                ),
              if (_slicer.arranging)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: ActionChip(key: const ValueKey('cancel-arrange'), avatar: const Icon(Icons.close, size: 18), label: const Text('Arranging… Cancel'), onPressed: _slicer.cancelArrange),
                ),
            ],
          ),
        ),
        // Over the plate, so that they take nothing from the settings below it.
        if (undo && _slicer.hasParts)
          Positioned(
            left: 8,
            right: 8,
            bottom: 8,
            child: Row(
              children: [
                ..._undoButtons(),
                if (_slicer.offersArrange && _slicer.partsInAll > 1)
                  IconButton.filledTonal(key: const ValueKey('arrange'), tooltip: 'Arrange', onPressed: _slicer.canArrange ? _arrange : null, icon: const Icon(Icons.dashboard_outlined)),
                const SizedBox(width: 6),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.tonal(
                      key: const ValueKey('parts'),
                      style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12)),
                      onPressed: () => unawaited(showParts(context, _slicer, onArrange: _arrange)),
                      child: Text(_slicer.parts.length == 1 ? '1 part' : '${_slicer.parts.length} parts', maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  TextStyle _small(BuildContext context) => TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant);

  /// The worst that is said about a setting.
  WarningLevel? _levelOf(String cause) => _warnings.where((w) => w.causes.contains(cause)).firstOrNull?.level;

  void _showWarnings() => unawaited(showWarnings(context, _slicer));

  void _showWaysUp() => unawaited(showWaysUp(context, _slicer));

  // ---------------------------------------------------------------------------------------------- the part's tools

  Widget _withKeys(Widget child) => CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.keyZ, control: true): _slicer.undo,
          const SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true): _slicer.redo,
          const SingleActivator(LogicalKeyboardKey.keyY, control: true): _slicer.redo,
          const SingleActivator(LogicalKeyboardKey.escape): () => _slicer.select(null),
          for (final key in const [LogicalKeyboardKey.delete, LogicalKeyboardKey.backspace])
            SingleActivator(key): () {
              if (_slicer.selected case final part?) _slicer.remove(part);
            },
        },
        child: Focus(autofocus: true, child: child),
      );

  List<Widget> _undoButtons() => [
        for (final (name, label, icon, action) in [
          ('undo', 'Undo', Icons.undo, _slicer.canUndo ? _slicer.undo : null),
          ('redo', 'Redo', Icons.redo, _slicer.canRedo ? _slicer.redo : null),
        ])
          Padding(padding: const EdgeInsets.only(right: 6), child: IconButton.filledTonal(key: ValueKey(name), tooltip: label, onPressed: action, icon: Icon(icon))),
      ];

  List<Widget> _toolButtons(BuildContext context) => [
        for (final (tool, label, icon) in const [
          (PartTool.move, 'Move', Icons.open_with),
          (PartTool.turn, 'Turn', Icons.rotate_left),
          (PartTool.layFlat, 'Lay flat', Icons.download_outlined),
          (PartTool.size, 'Size', Icons.aspect_ratio),
          (PartTool.copies, 'Copies', Icons.copy_all_outlined),
        ])
          ChoiceChip(
            key: ValueKey('tool-${tool.name}'),
            showCheckmark: false,
            avatar: Icon(icon, size: 18),
            label: Text(label),
            selected: _slicer.selected != null && _slicer.tool == tool,
            onSelected: _slicer.selected == null ? null : (_) => _slicer.chooseTool(tool),
          ),
        if (_slicer.offersWaysUp)
          ActionChip(
            key: const ValueKey('best-way-up'),
            avatar: const Icon(Icons.threed_rotation, size: 18),
            label: const Text('Best way up'),
            onPressed: _slicer.canFindWaysUp ? _showWaysUp : null,
          )
        else if (_slicer.onDevice)
          ActionChip(
            key: const ValueKey('best-way-up'),
            avatar: const Icon(Icons.threed_rotation, size: 18),
            label: const Text('Best way up'),
            onPressed: () => _say('Finding the best way up needs a server. You can still tip a part over, or lay it on a face.'),
          ),
      ];

  Widget _arrangeChip() => ActionChip(
        key: const ValueKey('arrange'),
        avatar: const Icon(Icons.dashboard_outlined, size: 18),
        label: const Text('Arrange'),
        onPressed: _slicer.canArrange ? _arrange : null,
      );

  /// The numbers and buttons of the chosen tool.
  List<Widget> _toolControls(BuildContext context) {
    final part = _slicer.selected;
    if (part == null) return [Text(_slicer.parts.isEmpty ? 'This plate is empty.' : 'Click a part to change it.', style: _small(context))];
    Widget number(String key, String label, String value, VoidCallback onTap) =>
        ConstrainedBox(constraints: const BoxConstraints(minWidth: 84), child: IntrinsicWidth(child: SlicerChoice(key: ValueKey(key), label: label, value: value, onTap: onTap)));
    Widget button(String key, String label, VoidCallback action) => OutlinedButton(
          key: ValueKey(key),
          style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 14)),
          onPressed: _slicer.canMove ? action : null,
          child: Text(label),
        );
    return switch (_slicer.tool) {
      PartTool.move => [
          number('place-x', 'X', '${formatNumber(part.placement.x, decimals: 1)} mm', () => _typePlace(alongX: true)),
          number('place-y', 'Y', '${formatNumber(part.placement.y, decimals: 1)} mm', () => _typePlace(alongX: false)),
          button('centre', 'Centre', _slicer.centre),
        ],
      PartTool.turn => [
          number('angle', 'Angle', '${formatNumber(part.placement.turn, decimals: 1)}°', _typeAngle),
          button('turn-left', '-90°', () => _slicer.turnBy(-90)),
          button('turn-right', '+90°', () => _slicer.turnBy(90)),
          button('tip-forwards', 'Tip forwards', () => _slicer.tip(TipWay.forwards)),
          button('tip-sideways', 'Tip sideways', () => _slicer.tip(TipWay.sideways)),
        ],
      PartTool.layFlat => [Text('Tap the face that should go on the plate.', style: _small(context))],
      PartTool.size => [
          number('size-percent', 'Size', '${formatNumber(part.placement.scale * 100, decimals: 1)}%', _typePercent),
          for (final (i, (key, label)) in const [('size-x', 'Width'), ('size-y', 'Depth'), ('size-z', 'Height')].indexed)
            number(key, label, '${formatNumber(_sidesOf(part)[i], decimals: 1)} mm', () => _typeSide(i, label)),
          button('mirror', 'Mirror', _slicer.mirror),
          if (part.placement.scale != 1) button('size-reset', 'Original size', () => _slicer.resizeTo(1)),
          if (_sizeNote(part) case final note?) Text(note, key: const ValueKey('size-note'), style: _small(context)),
        ],
      PartTool.copies => copiesControls(context, _slicer, number: number, small: _small(context), withButton: LayoutModeScope.isDesktop(context)),
    };
  }

  Widget _wrap(List<Widget> children) => Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: children);

  /// A phone: in place of the settings while a part is selected.
  Widget _partPanel(BuildContext context, {required bool cramped}) => Column(
        key: const ValueKey('part-panel'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (_slicer.selected!.kept) const Padding(padding: EdgeInsets.only(right: 4), child: Icon(Icons.push_pin, size: 16, semanticLabel: 'Kept here')),
              Expanded(child: Text(_slicer.selected!.name, style: Theme.of(context).textTheme.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis)),
              // Up here it is always in sight, whatever the size of the text.
              if (_slicer.tool == PartTool.copies)
                Expanded(flex: 2, child: Align(alignment: Alignment.centerRight, child: AddCopiesButton(slicer: _slicer)))
              else ...[
                PartMenu(slicer: _slicer, part: _slicer.selected!),
                TextButton(key: const ValueKey('part-done'), onPressed: () => _slicer.select(null), child: const Text('Done')),
              ],
            ],
          ),
          // Little room: one row to slide along, so that the chosen tool's own controls can be seen.
          if (cramped)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [for (final button in _toolButtons(context)) Padding(padding: const EdgeInsets.only(right: 8), child: button)]),
            )
          else
            _wrap(_toolButtons(context)),
          const SizedBox(height: 8),
          _wrap(_toolControls(context)),
          ..._messages(context),
          const SizedBox(height: 10),
        ],
      );

  /// A PC: above the plate, always. Very large text scrolls.
  Widget _toolBar(BuildContext context, double most) => Container(
        key: const ValueKey('tool-bar'),
        constraints: BoxConstraints(maxHeight: most),
        decoration: BoxDecoration(border: Border(bottom: BorderSide(color: Theme.of(context).dividerColor))),
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _wrap([..._toolButtons(context), if (_slicer.offersArrange) _arrangeChip(), ..._undoButtons()]),
              const SizedBox(height: 6),
              // As tall as its tallest tool, so that the plate below does not jump.
              ConstrainedBox(constraints: const BoxConstraints(minHeight: 54), child: Align(alignment: Alignment.centerLeft, child: _wrap(_toolControls(context)))),
            ],
          ),
        ),
      );

  /// What has become of the design that parts came from.
  List<Widget> _designMessages() {
    final newer = _slicer.partsWith(DesignNews.newer), gone = _slicer.newlyGone;
    final leaving = {for (final part in newer) ..._slicer.goneFrom(part)};
    final name = switch (OpenDesign.current?.name ?? '') { '' => 'the design', final name => name };
    return [
      if (leaving.isNotEmpty)
        SlicerMessage(
          key: const ValueKey('design-leaving'),
          text: '${leaving.join(', ')} ${leaving.length == 1 ? 'is' : 'are'} no longer in $name. Update leaves ${leaving.length == 1 ? 'it' : 'them'} out.',
        ),
      if (newer.isNotEmpty)
        SlicerMessage(
          key: const ValueKey('design-news'),
          text: newer.length == 1
              ? 'There is a newer version of ${newer.single.name} in $name. It keeps its place, turn and size here.'
              : 'There are newer versions of ${newer.length} parts in $name. They keep their places, turns and sizes here.',
          actions: [if (_slicer.canEdit) (newer.length == 1 ? 'Update' : 'Update all', () => unawaited(_slicer.updateFromDesign()))],
        ),
      if (gone.isNotEmpty)
        SlicerMessage(
          key: const ValueKey('design-gone'),
          text: gone.length == 1 ? '${gone.single.name} is no longer in $name. The part here stays as it is.' : '${gone.length} parts are no longer in $name. They stay here as they are.',
          actions: [('OK', _slicer.dropGone)],
        ),
    ];
  }

  /// What is wrong with where the parts stand, and why the last thing asked for was not done.
  List<Widget> _partMessages() {
    const most = 3;
    final said = <PlatePart>{}, bad = <PlatePart>[];
    for (final part in _slicer.misplaced) {
      // Two that overlap are one problem.
      if (part.problem == PlateProblem.overlap && part.overlapping.every(said.contains)) continue;
      said.add(part);
      bad.add(part);
    }
    // The one in hand first.
    final chosen = _slicer.selected;
    if (chosen != null && bad.remove(chosen)) bad.insert(0, chosen);
    return [
      if (_slicer.tooMany)
        SlicerMessage(
          key: const ValueKey('too-many'),
          bad: true,
          text: 'There are ${_slicer.parts.length} parts on this plate, and one print can have $kMostOnPlate at most. Move some to another plate.',
          actions: [if (_slicer.canArrange) ('Arrange', _arrange)],
        ),
      for (final part in bad.take(most))
        SlicerMessage(key: ValueKey('misplaced-${part.id}'), bad: true, text: _whatIsWrong(part), actions: _slicer.dragging ? const [] : _waysOut(part)),
      if (bad.length > most) SlicerMessage(key: const ValueKey('misplaced-more'), bad: true, text: 'And ${bad.length - most} more like this.', actions: [if (_slicer.canArrange) ('Arrange', _arrange)]),
      if (_slicer.toolProblem case final problem?) SlicerMessage(key: const ValueKey('tool-problem'), text: problem),
    ];
  }

  String _whatIsWrong(PlatePart part) {
    final problem = part.problem!;
    if (problem == PlateProblem.overlap) {
      final others = part.overlapping, more = others.length - 1;
      return '${part.name} overlaps ${others.first.name}${more == 0 ? '' : ' and $more more'}.${_slicer.dragging || _slicer.canFix(part) ? '' : ' There is no room to move them apart.'}';
    }
    if (_slicer.dragging || _slicer.canFix(part)) return '${part.name} ${problem.words}';
    final why = problem == PlateProblem.tooTall
        ? 'It is too tall whichever way it is tipped.'
        : _slicer.fitsAlone(part)
            ? 'There is no room for it here.'
            : 'It is too large this way up: tip it over, or choose a larger printer.';
    return '${part.name} ${problem.words} $why';
  }

  List<(String, VoidCallback)> _waysOut(PlatePart part) => [
        if (_slicer.canFix(part)) ('Fix', () => _slicer.fix(part)),
        if (!_slicer.fitsAlone(part))
          ('Shrink to fit', () => _slicer.shrinkToPlate(part))
        else if (!_slicer.canFix(part)) ...[
          ('Put it on a new plate', () => _slicer.moveToPlate(part, null)),
          if (_slicer.canArrange) ('Arrange', _arrange),
        ],
      ];

  /// The settings and whatever needs saying about them.
  Widget _panel(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // A PC shows no other panel for them, and below the settings nobody would see why Slice is off.
          if (LayoutModeScope.isDesktop(context))
            if (_partMessages() case final said when said.isNotEmpty) ...[...said, const SizedBox(height: 12)],
          TimeSlider(slicer: _slicer),
          LayoutBuilder(
            builder: (context, box) {
              const gap = 8.0;
              final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
              final columns = (box.maxWidth / (82 * scale)).floor().clamp(1, box.maxWidth < 320 ? 2 : 4);
              final width = (box.maxWidth - gap * (columns - 1)) / columns;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [for (final name in SettingName.all) SizedBox(width: width, child: _settingTile(context, name))],
              );
            },
          ),
          Wrap(children: [_allSettingsButton(context), _askAiButton()]),
          ..._messages(context),
          const SizedBox(height: 10),
        ],
      );

  Widget _settingTile(BuildContext context, String name) {
    final needed = _slicer.supportsNeeded;
    final value = name != SettingName.supports
        ? settingText(_slicer, name)
        : switch ((needed, _slicer.supportsOn)) {
            (true, true) => 'Needed, on',
            (true, false) => 'Needed, off',
            (false, false) => 'Not needed',
            (_, true) => 'On',
            (_, false) => 'Off',
          };
    return SlicerChoice(
      key: ValueKey('setting-$name'),
      label: _shortNames[name]!,
      value: value,
      changed: _slicer.isChanged(name),
      onUnlock: _slicer.isLocked(name) ? () => _slicer.unlock(name) : null,
      level: _slicer.sliceProblem?.field == name ? WarningLevel.red : _levelOf(name),
      onTap: () => editSetting(context, _slicer, name),
    );
  }

  static const Map<String, String> _shortNames = {
    SettingName.nozzle: 'Nozzle',
    SettingName.bed: 'Bed',
    SettingName.speed: 'Speed',
    SettingName.layerHeight: 'Layer',
    SettingName.walls: 'Walls',
    SettingName.infill: 'Infill',
    SettingName.supports: 'Supports',
    SettingName.bedGrip: 'Bed grip',
  };

  /// Also says how many of those that have no box here are not as the printer has them, and marks one the server refused.
  Widget _allSettingsButton(BuildContext context) {
    final others = _slicer.allSettings.where((about) => !SettingName.all.contains(about.name));
    if (others.isEmpty) return const SizedBox.shrink();
    final changed = others.where((about) => _slicer.isChanged(about.name)).length, wrong = others.any((about) => about.name == _slicer.sliceProblem?.field);
    return TextButton.icon(
      key: const ValueKey('all-settings'),
      style: wrong ? TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error) : null,
      onPressed: () => pushHomeRoute<void>(context, (_) => AllSettingsScreen(slicer: _slicer)),
      icon: const Icon(Icons.tune, size: 18),
      label: Text(changed == 0 ? 'All settings' : 'All settings · $changed more changed'),
    );
  }

  Widget _askAiButton() => _slicer.offline != null || _slicer.stage != SlicerStage.ready
      ? const SizedBox.shrink()
      : TextButton.icon(
          key: const ValueKey('ask-ai'),
          onPressed: _slicer.settingUp ? null : _askAi,
          icon: const Icon(Icons.auto_awesome_outlined, size: 18),
          label: const Text('Ask an AI'),
        );

  Future<void> _askAi() async {
    if (await askAi(context, _slicer, AiJob.tune, doors: widget.ai) != null) _say('The new settings are in. Each one can be put back under All settings.');
  }

  (String, VoidCallback) get _toServer => _slicer.serverProblem?.code == kNoServer ? ('Server settings', _openServer) : ('Try the server', _tryServer);

  /// The server has gone in the middle: it is offered, and never done by itself.
  bool _deviceInstead(SlicerApiException problem) => _slicer.offersDevice && kServerGone.contains(problem.code);

  List<Widget> _messages(BuildContext context) {
    final setup = _slicer.setupProblem, open = _slicer.openProblem, slice = _slicer.sliceProblem;
    final result = _slicer.outOfDate ? null : _slicer.result;
    return [
      if (_slicer.offline case final problem?)
        _slicer.onDevice
            ? SlicerMessage(
                key: const ValueKey('offline'),
                text: '${problem.message} The plate stays as it is. To slice it here, choose another printer.',
                actions: [('Choose a printer', _pickPrinter), _toServer],
              )
            : SlicerMessage(
                key: const ValueKey('offline'),
                text: '${problem.message} The plate is as you left it, but it can\'t be sliced now.',
                actions: [if (_slicer.offersDevice) ('Use the offline slicer', _useDevice), if (problem.code != kNoServer) ('Try again', _start), ('Server settings', _openServer)],
              )
      // On its own because the server failed, not because there is none.
      else if (_slicer.onDevice && !_slicer.serverIsBack)
        if (_slicer.serverProblem case final problem? when problem.code != kNoServer)
          SlicerMessage(key: const ValueKey('no-server-now'), text: '${problem.message} The app slices by itself meanwhile.', actions: [_toServer, ('Server settings', _openServer)]),
      if (_slicer.serverIsBack)
        SlicerMessage(key: const ValueKey('server-is-back'), text: 'The server can slice this now. What was sliced here is then sliced again.', actions: [('Use the full slicer', _start)]),
      if (!LayoutModeScope.isDesktop(context)) ..._partMessages(),
      ..._designMessages(),
      if (_slicer.keepProblem case final problem?) SlicerMessage(key: const ValueKey('keep-problem'), bad: true, text: problem, actions: [('OK', _slicer.dropKeepProblem)]),
      if (setup != null)
        SlicerMessage(
          key: const ValueKey('setup-problem'),
          bad: true,
          text: setup.message,
          actions: [('Try again', _slicer.retrySetup), ('Keep the old one', _slicer.dropSetupProblem), if (_deviceInstead(setup)) ('Use the offline slicer', _useDevice)],
        ),
      if (result != null && _slicer.parts.length >= kManyParts)
        SlicerMessage(key: const ValueKey('many-parts'), text: '${_slicer.parts.length} parts in one print of ${formatPrintTime(result.seconds)}. If one comes loose it can spoil the others.'),
      if (_slicer.setupNotice case final notice?) SlicerMessage(key: const ValueKey('setup-notice'), bad: true, text: notice, actions: [('OK', _slicer.dropSetupNotice), if (_slicer.saysSettingsWait) ('Forget them', _slicer.forgetWaiting)]),
      if (_slicer.partsNotice case final notice?) SlicerMessage(key: const ValueKey('parts-notice'), bad: true, text: notice, actions: [('OK', _slicer.dropPartsNotice)]),
      if (open != null) SlicerMessage(key: const ValueKey('open-problem'), bad: true, text: open, actions: [('OK', _slicer.dropOpenProblem)]),
      if (slice != null) SlicerMessage(key: const ValueKey('slice-problem'), bad: true, text: slice.message, actions: [if (_deviceInstead(slice)) ('Use the offline slicer', _useDevice)]),
      // The first is beside the result, always.
      if (result != null)
        for (final (i, note) in result.notes.skip(1).indexed) SlicerMessage(key: ValueKey('slice-note-$i'), text: note),
      if (_warnings.firstOrNull case final worst? when worst.level != WarningLevel.yellow)
        SlicerMessage(
          key: ValueKey('warning-${worst.id}'),
          level: worst.level,
          text: '${worst.text} ${worst.cost}',
          actions: [
            if (worst.fix case final fix?) (fix.label, () => _slicer.setSettings(fix.changes)),
            if (worst.causes.contains(SettingName.supports) && _slicer.canFindWaysUp) ('Try other ways up', _showWaysUp),
            if (_warnings.length > 1) ('See all ${_warnings.length}', _showWarnings),
          ],
        ),
      if (result != null && !result.fullyChecked)
        const SlicerMessage(
          key: ValueKey('partly-checked'),
          text: "We checked what we could of this file. Some of its steps are stored in the printer, where we can't see them.",
        ),
      if (result != null && _slicer.asksPrice)
        SlicerMessage(
          key: const ValueKey('ask-price'),
          text: 'Add the price of this filament to see what a print costs.',
          actions: [('Add price', _setPrice), ('Not now', () => _slicer.setPrice(null))],
        ),
    ];
  }

  /// The time, weight and buttons. Large text scrolls inside [mostText], so that the buttons are always there.
  Widget _resultBar(BuildContext context, double mostText, {required bool cramped}) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(border: Border(top: BorderSide(color: theme.dividerColor))),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_warnings.isNotEmpty) WorstWarning(key: const ValueKey('worst-warning'), warnings: _warnings, lines: cramped ? 1 : 2, onTap: _showWarnings),
          if (_showsResult)
            if (_slicer.result!.notes.firstOrNull case final note?)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(note, key: const ValueKey('offline-note'), style: _small(context).copyWith(fontWeight: FontWeight.w600), maxLines: cramped ? 1 : 2, overflow: TextOverflow.ellipsis),
              ),
          Row(children: [Expanded(child: ConstrainedBox(constraints: BoxConstraints(maxHeight: mostText), child: SingleChildScrollView(child: _resultText(context)))), const SizedBox(width: 8), ..._buttons()]),
          // On one line, whatever the size of the text: a short screen has no height to spare.
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: InkWell(
                  key: const ValueKey('slicing-by'),
                  onTap: _openAbout,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text('Slicing by ${_slicer.onDevice ? 'Kiri:Moto (GridSpace)' : _slicer.info?.engine ?? 'OrcaSlicer'}', style: _small(context), maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                ),
              ),
              if (_slicer.layers == null && _showsResult && _slicer.canSeeLayers)
                Flexible(
                  child: InkWell(
                    key: const ValueKey('see-layers'),
                    onTap: () => unawaited(_slicer.showLayers()),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 6, 0, 6),
                      child: Text(
                        'See layers ›',
                        style: _small(context).copyWith(color: theme.colorScheme.primary, fontWeight: FontWeight.w600),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _resultText(BuildContext context) {
    final result = _slicer.result;
    final Widget child;
    final elsewhere = _slicer.slicingPlate != null && _slicer.slicingPlate != _slicer.plate;
    if (elsewhere && !_showsResult) {
      child = Text('Slicing plate ${_slicer.numberOf(_slicer.slicingPlate!)}…', key: const ValueKey('slice-progress'));
    } else if (_slicer.slicing && !elsewhere) {
      child = Text(
        _slicer.onDevice ? 'Slicing on this device…' : switch (_slicer.phase) {
          SlicePhase.sending => _slicer.parts.length > 1 ? 'Sending the parts…' : 'Sending the part…',
          SlicePhase.ordering => _slicer.parts.length > 1 ? 'The server is checking the parts…' : 'The server is checking the part…',
          SlicePhase.waiting => 'Waiting for the server…',
          _ => 'Slicing…',
        },
        key: const ValueKey('slice-progress'),
      );
    } else if (_slicer.misplaced.isNotEmpty || _slicer.tooMany) {
      child = Text('Fix the problem to slice', key: const ValueKey('fix-first'), style: _small(context));
    } else if (result == null) {
      child = Text(_slicer.parts.isEmpty ? 'Nothing on the plate' : 'Not sliced yet', style: _small(context));
    } else {
      final old = _slicer.outOfDate;
      final cost = _slicer.costText;
      child = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            formatPrintTime(result.seconds),
            key: const ValueKey('print-time'),
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w600,
              color: old ? Theme.of(context).disabledColor : null,
              decoration: old ? TextDecoration.lineThrough : null,
            ),
          ),
          if (old)
            Text('Out of date: slice again', key: const ValueKey('out-of-date'), style: _small(context).copyWith(color: Theme.of(context).colorScheme.error))
          else ...[
            _FinishTime(seconds: result.seconds, now: widget.now, style: _small(context)),
            InkWell(
              key: const ValueKey('cost'),
              onTap: _setPrice,
              child: Text([formatGrams(result.grams), if (cost != null) cost].join(' · '), style: _small(context)),
            ),
          ],
        ],
      );
    }
    return child;
  }

  /// The plate on the screen has a finished file, whatever another one is doing.
  bool get _showsResult => _slicer.result != null && !_slicer.outOfDate;

  List<Widget> _buttons() {
    if (_slicer.slicing && (_slicer.slicingPlate == _slicer.plate || !_showsResult)) return [const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)), const SizedBox(width: 12), OutlinedButton(key: const ValueKey('cancel-slice'), onPressed: _cancelSlice, child: const Text('Cancel'))];
    final save = widget.saveFile ?? savePrintFile, share = widget.shareFile ?? sharePrintFile;
    if (_showsResult) {
      return [
        if (canSharePrintFiles || widget.shareFile != null) ...[
          IconButton(key: const ValueKey('share'), tooltip: 'Share', onPressed: _slicer.canSave ? () => _keep(share) : null, icon: const Icon(Icons.share_outlined)),
          const SizedBox(width: 4),
        ],
        FilledButton(key: const ValueKey('save'), onPressed: _slicer.canSave ? () => _keep(save) : null, child: Text(_slicer.saving && !_slicer.onDevice ? 'Fetching…' : 'Save')),
      ];
    }
    return [
      if (_slicer.result != null) ...[
        const OutlinedButton(key: ValueKey('save'), onPressed: null, child: Text('Save')),
        const SizedBox(width: 8),
      ],
      FilledButton(key: const ValueKey('slice'), onPressed: _slicer.canSlice ? _slice : null, child: const Text('Slice')),
    ];
  }
}

/// Where parts sent from another screen go when there are some on the plate already.
enum _Where { thisPlate, newPlate, newPrint }

/// "Done about 19:20 if you start now", kept right while it is on the screen.
class _FinishTime extends StatefulWidget {
  const _FinishTime({required this.seconds, required this.now, this.style, this.withDuration = false});

  final double seconds;
  final DateTime Function() now;
  final TextStyle? style;
  final bool withDuration;

  @override
  State<_FinishTime> createState() => _FinishTimeState();
}

class _FinishTimeState extends State<_FinishTime> {
  late final Timer _tick = Timer.periodic(const Duration(seconds: 10), (_) => setState(() {}));

  @override
  void initState() {
    super.initState();
    _tick;
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final done = 'one about ${formatFinish(widget.seconds, widget.now())} if you start now';
    return Text(widget.withDuration ? '${formatPrintTime(widget.seconds)}, d$done.' : 'D$done', key: const ValueKey('finish-time'), style: widget.style);
  }
}
