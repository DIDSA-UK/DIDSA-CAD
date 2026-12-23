/// The Slicer: open a model, see it on the printer's plate, slice it on the server, save the print file.
///
/// Phone: printer and filament on top, the plate in the middle, settings and the result below. PC: parts on the left, the plate in the
/// middle, everything else on the right (`docs/slicer-ux/`).
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../home/home_theme.dart' show pushHomeRoute;
import '../home/server_screen.dart';
import '../layout/layout_mode.dart';
import 'about_screen.dart';
import 'part_placement.dart';
import 'plate_geometry.dart';
import 'plate_view.dart';
import 'print_warnings.dart';
import 'slicer_api.dart';
import 'slicer_controller.dart';
import 'slicer_files.dart';
import 'slicer_format.dart';
import 'slicer_part.dart';
import 'slicer_pickers.dart';
import 'time_slider.dart';
import 'warning_widgets.dart';
import 'ways_up_sheet.dart';

class SlicerScreen extends StatefulWidget {
  const SlicerScreen({super.key, this.httpClient, this.controller, this.pickModel, this.saveFile, this.shareFile, this.now = DateTime.now});

  /// Overridable for tests: the network, the state, the system's file dialogs and the clock.
  final http.Client? httpClient;
  final SlicerController? controller;
  final Future<PickedModel?> Function()? pickModel;
  final Future<SaveOutcome> Function(File file, String name)? saveFile;
  final Future<SaveOutcome> Function(File file, String name)? shareFile;
  final DateTime Function() now;

  @override
  State<SlicerScreen> createState() => _SlicerScreenState();
}

class _SlicerScreenState extends State<SlicerScreen> {
  late final SlicerController _slicer = widget.controller ?? SlicerController(api: SlicerApi(httpClient: widget.httpClient));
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
    _slicer.addListener(_watchButton);
    unawaited(_slicer.start());
  }

  @override
  void dispose() {
    _justSliced?.cancel();
    _justDone?.cancel();
    _slicer.removeListener(_watchButton);
    if (widget.controller == null) _slicer.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------------------------- what the buttons do

  Future<void> _openPart() async {
    final PickedModel? picked;
    try {
      picked = await (widget.pickModel ?? pickModelFile)();
    } catch (error) {
      _say("Couldn't open that file: $error");
      return;
    }
    if (picked == null || !mounted) return;
    await _slicer.openFile(path: picked.path, name: picked.name, extension: picked.extension, askUnit: _askUnit);
  }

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

  Future<void> _pickPrinter() async {
    final id = await pickPrinter(context, printers: _slicer.printers, chosen: _slicer.printer?.id);
    if (id != null) await _slicer.choosePrinter(id);
  }

  Future<void> _pickFilament() async {
    final id = await pickFilament(context, filaments: _slicer.filaments, chosen: _slicer.filament?.id);
    if (id != null) await _slicer.chooseFilament(id);
  }

  Future<void> _edit(String name) async {
    final line = _slicer.wallLineMm;
    switch (name) {
      case SettingName.supports:
        final word = await pickWord(context, title: 'Supports', chosen: '${_slicer.setting(name)}', words: const [
          (value: 'off', label: 'Off', help: 'Quicker, less plastic, nothing to break off.'),
          (value: 'on', label: 'On', help: 'Prints pillars under anything that would hang in the air. You break them off afterwards.'),
        ]);
        if (word != null) _slicer.setSetting(name, word);
      case SettingName.bedGrip:
        final word = await pickWord(context, title: 'Bed grip', chosen: '${_slicer.setting(name)}', words: const [
          (value: 'off', label: 'Off', help: 'Nothing round the part.'),
          (value: 'auto', label: 'Auto', help: 'Adds a thin rim when the part looks likely to come loose.'),
          (value: 'on', label: 'On', help: 'Always prints a thin rim round the part, to hold it down. You peel it off afterwards.'),
        ]);
        if (word != null) _slicer.setSetting(name, word);
      case SettingName.walls:
        await _editNumber(
          name,
          title: 'Wall thickness',
          unit: 'mm',
          help: 'How thick the outside of the part is. Thicker is stronger and slower.',
          value: wallsToMm(_slicer.number(name).round(), line),
          usual: wallsToMm((_slicer.defaultFor(name) as num? ?? 0).round(), line),
          check: (mm) => mm < line / 2 || mm > line * 10.5 ? 'Choose from ${formatNumber(line)} to ${formatNumber(line * 10)} mm.' : null,
          note: (mm) {
            final walls = mmToWalls(mm, line);
            return 'The nozzle lays lines ${formatNumber(line, decimals: 3)} mm wide, so this is $walls ${walls == 1 ? 'line' : 'lines'}: ${formatNumber(wallsToMm(walls, line))} mm.';
          },
          convert: (mm) => mmToWalls(mm, line),
        );
      case SettingName.nozzle:
        final filament = _slicer.filament;
        final range = filament == null ? null : nozzleRange(filament);
        await _editNumber(
          name,
          title: 'Nozzle temperature',
          unit: '°C',
          help: range == null ? 'How hot the plastic is melted.' : 'How hot the plastic is melted. For this filament: $range.',
          note: (c) => range != null && (c < filament!.nozzleLowC! || c > filament.nozzleHighC!) ? 'Outside what this filament is meant for ($range).' : null,
        );
      case SettingName.bed:
        await _editNumber(name, title: 'Plate temperature', unit: '°C', help: 'How warm the plate is kept, so that the part sticks to it.');
      case SettingName.speed:
        await _editNumber(name, title: 'Speed', unit: 'mm/s', help: 'How fast the inside is printed. The outside goes slower, in proportion. The first layer keeps its own speed.');
      case SettingName.infill:
        await _editNumber(name, title: 'Infill', unit: '%', help: 'How much of the inside is plastic. 15% suits most parts; more is stronger, slower and heavier.');
      case SettingName.layerHeight:
        await _editNumber(
          name,
          title: 'Layer height',
          unit: 'mm',
          help: 'Thin layers look better and take longer. Choose one of the settings made for this printer, or type your own height.',
          qualities: _slicer.printer?.qualities ?? const [],
          quality: _slicer.quality?.id,
        );
    }
  }

  Future<void> _editNumber(
    String name, {
    required String title,
    required String unit,
    required String help,
    double? value,
    double? usual,
    String? Function(double)? check,
    String? Function(double)? note,
    Object Function(double)? convert,
    List<PrintQuality> qualities = const [],
    String? quality,
  }) async {
    final answer = await editNumber(
      context,
      title: title,
      unit: unit,
      help: help,
      value: value ?? _slicer.number(name),
      usual: usual ?? (_slicer.defaultFor(name) as num?)?.toDouble(),
      changed: _slicer.isChanged(name),
      check: check ?? (v) => _slicer.checkSetting(name, v),
      note: note,
      convert: convert,
      qualities: qualities,
      quality: quality,
    );
    if (answer == null) return;
    if (answer.quality case final chosen?) return _slicer.chooseQuality(chosen);
    if (answer.value case final typed?) return _slicer.setSetting(name, typed);
    _slicer.resetSetting(name);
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

  Future<double?> _typeNumber({required String title, required String unit, required String help, required double value, required String? Function(double) check}) async {
    final answer = await editNumber(context, title: title, unit: unit, help: help, value: value, usual: null, changed: false, check: check, signed: true);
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
            if (facts.first) ...[
              const SizedBox(height: 12),
              const Text(
                'This is your first file for this printer and filament. Stay with the print for the first few layers, and stop it if anything looks wrong.',
                key: ValueKey('first-print'),
                style: TextStyle(fontWeight: FontWeight.w600),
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
    await pushHomeRoute<bool>(context, (_) => ServerScreen(httpClient: widget.httpClient, note: 'Connect a server to use the slicer.'));
    if (mounted) await _slicer.start();
  }

  void _openAbout() => unawaited(pushHomeRoute<void>(context, (_) => AboutCreditsScreen(info: _slicer.info, httpClient: widget.httpClient)));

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
        return Scaffold(
          appBar: AppBar(
            toolbarHeight: 48,
            title: const Text('Slicer'),
            actions: [
              if (ready) ...[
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
                    if (desktop) return _withKeys(_wide(context, box, partsList: true));
                    // A phone on its side has no height for a plate above a panel.
                    return box.maxWidth > box.maxHeight && box.maxHeight < 520 ? _wide(context, box, partsList: false) : _tall(context, box);
                  },
                ),
            },
          ),
        );
      },
    );
  }

  String get _openLabel => _slicer.parts.isEmpty ? 'Open a part' : 'Open another part';

  Widget _unavailable(BuildContext context) {
    final problem = _slicer.setupProblem;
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
              Icon(Icons.cloud_off_outlined, size: 40, color: Theme.of(context).colorScheme.primary),
              const SizedBox(height: 16),
              Text(needsServer ? 'The slicer needs a server' : "The slicer isn't available", style: Theme.of(context).textTheme.titleLarge, textAlign: TextAlign.center),
              const SizedBox(height: 8),
              Text(problem?.message ?? '', textAlign: TextAlign.center),
              const SizedBox(height: 20),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton(key: const ValueKey('slicer-server'), onPressed: _openServer, child: const Text('Server settings')),
                  if (problem?.code != kNoServer) OutlinedButton(key: const ValueKey('slicer-retry'), onPressed: _slicer.start, child: const Text('Try again')),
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
          child: _Steady(hold: _slicer.dragging, child: Column(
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
                      if (_slicer.selected != null) _partPanel(context) else _panel(context),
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
        if (partsList) Container(width: 220, decoration: BoxDecoration(border: Border(right: line)), child: _partsList(context)),
        Expanded(
          child: partsList
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_slicer.parts.isNotEmpty) _Steady(hold: _slicer.dragging, child: _toolBar(context, box.maxHeight * 0.4)),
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
                      if (!partsList && _slicer.selected != null) _partPanel(context) else _panel(context),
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

  Widget _partsList(BuildContext context) => ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Text('On this plate', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          if (_slicer.parts.isEmpty) Text('Nothing yet', style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
          for (final part in _slicer.parts)
            _Card(
              key: ValueKey('part-${part.id}'),
              border: part.problem != null ? Theme.of(context).colorScheme.error : (part == _slicer.selected ? Theme.of(context).colorScheme.primary : null),
              onTap: () => _slicer.select(part),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(part.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 2),
                  Text(formatSize(part.model.size), style: _small(context)),
                ],
              ),
            ),
        ],
      );

  Widget _printerCard() {
    final printer = _slicer.printer!;
    final notes = [if (!isTestedPrinter(printer.name)) kNotTested, if (!_slicer.printerFullyCheckable) kNotCheckable];
    return _Choice(
      key: const ValueKey('choose-printer'),
      label: 'Printer · ${formatNumber(printer.nozzleMm)} mm nozzle',
      value: printerDisplayName(printer.name),
      note: notes.isEmpty ? null : notes.join('. '),
      onTap: _pickPrinter,
    );
  }

  Widget _filamentCard() => _Choice(
        key: const ValueKey('choose-filament'),
        label: 'Filament',
        value: _slicer.filament!.name,
        level: _levelOf(kFilamentCause),
        onTap: _pickFilament,
      );

  Widget _plateArea(BuildContext context, {bool undo = true}) => Stack(
        fit: StackFit.expand,
        children: [
          PlateView(key: _plate, slicer: _slicer),
          if (_slicer.opening || _slicer.settingUp || _slicer.tipping) const Positioned(left: 0, right: 0, top: 0, child: LinearProgressIndicator(key: ValueKey('slicer-busy'))),
          if (_slicer.parts.isEmpty && !_slicer.opening)
            Center(
              child: FilledButton.icon(key: const ValueKey('open-first-part'), onPressed: _openPart, icon: const Icon(Icons.folder_open), label: const Text('Open a part to print')),
            ),
          if (undo && _slicer.parts.isNotEmpty) Positioned(left: 8, bottom: 8, child: Row(mainAxisSize: MainAxisSize.min, children: _undoButtons())),
        ],
      );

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
          ),
      ];

  /// The numbers and buttons of the chosen tool.
  List<Widget> _toolControls(BuildContext context) {
    final part = _slicer.selected;
    if (part == null) return [Text('Click a part to move or turn it.', style: _small(context))];
    Widget number(String key, String label, String value, VoidCallback onTap) =>
        ConstrainedBox(constraints: const BoxConstraints(minWidth: 84), child: IntrinsicWidth(child: _Choice(key: ValueKey(key), label: label, value: value, onTap: onTap)));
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
    };
  }

  Widget _wrap(List<Widget> children) => Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: children);

  /// A phone: in place of the settings while a part is selected.
  Widget _partPanel(BuildContext context) => Column(
        key: const ValueKey('part-panel'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(_slicer.selected!.name, style: Theme.of(context).textTheme.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis)),
              TextButton(key: const ValueKey('part-done'), onPressed: () => _slicer.select(null), child: const Text('Done')),
            ],
          ),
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
              _wrap([..._toolButtons(context), ..._undoButtons()]),
              const SizedBox(height: 6),
              // As tall as its tallest tool, so that the plate below does not jump.
              ConstrainedBox(constraints: const BoxConstraints(minHeight: 54), child: Align(alignment: Alignment.centerLeft, child: _wrap(_toolControls(context)))),
            ],
          ),
        ),
      );

  /// What is wrong with where the parts stand, and why the last tap on a face did nothing.
  List<Widget> _partMessages() => [
        for (final part in _slicer.misplaced)
          _Message(
            key: ValueKey('misplaced-${part.id}'),
            bad: true,
            text: '${part.name} ${part.problem!.words}${_slicer.dragging || _slicer.canFix(part) ? '' : ' ${_noFix(part.problem!)}'}',
            actions: [if (_slicer.canFix(part)) ('Fix', () => _slicer.fix(part))],
          ),
        if (_slicer.toolProblem case final problem?) _Message(key: const ValueKey('tool-problem'), text: problem),
      ];

  String _noFix(PlateProblem problem) =>
      problem == PlateProblem.tooTall ? 'It is too tall whichever way it is tipped.' : 'There is no room for it this way up: tip it over, or choose a larger printer.';

  /// The settings and whatever needs saying about them.
  Widget _panel(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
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
          ..._messages(context),
          const SizedBox(height: 10),
        ],
      );

  Widget _settingTile(BuildContext context, String name) {
    String number(String unit) => '${formatNumber(_slicer.number(name))}$unit';
    final needed = _slicer.supportsNeeded;
    final (label, value) = switch (name) {
      SettingName.nozzle => ('Nozzle', number(' °C')),
      SettingName.bed => ('Bed', number(' °C')),
      SettingName.speed => ('Speed', number(' mm/s')),
      SettingName.layerHeight => ('Layer', number(' mm')),
      SettingName.walls => ('Walls', '${formatNumber(wallsToMm(_slicer.number(name).round(), _slicer.wallLineMm))} mm'),
      SettingName.infill => ('Infill', number('%')),
      SettingName.supports => (
          'Supports',
          switch ((needed, _slicer.supportsOn)) {
            (true, true) => 'Needed, on',
            (true, false) => 'Needed, off',
            (false, false) => 'Not needed',
            (_, true) => 'On',
            (_, false) => 'Off',
          },
        ),
      _ => ('Bed grip', switch (_slicer.setting(name)) { 'on' => 'On', 'off' => 'Off', _ => 'Auto' }),
    };
    return _Choice(
      key: ValueKey('setting-$name'),
      label: label,
      value: value,
      changed: _slicer.isChanged(name),
      onUnlock: _slicer.isLocked(name) ? () => _slicer.unlock(name) : null,
      level: _slicer.sliceProblem?.field == name ? WarningLevel.red : _levelOf(name),
      onTap: () => _edit(name),
    );
  }

  List<Widget> _messages(BuildContext context) {
    final setup = _slicer.setupProblem, open = _slicer.openProblem, slice = _slicer.sliceProblem;
    final result = _slicer.outOfDate ? null : _slicer.result;
    return [
      ..._partMessages(),
      if (setup != null)
        _Message(
          key: const ValueKey('setup-problem'),
          bad: true,
          text: setup.message,
          actions: [('Try again', _slicer.retrySetup), ('Keep the old one', _slicer.dropSetupProblem)],
        ),
      if (open != null) _Message(key: const ValueKey('open-problem'), bad: true, text: open, actions: [('OK', _slicer.dropOpenProblem)]),
      if (slice != null) _Message(key: const ValueKey('slice-problem'), bad: true, text: slice.message),
      if (_warnings.firstOrNull case final worst? when worst.level != WarningLevel.yellow)
        _Message(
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
        const _Message(
          key: ValueKey('partly-checked'),
          text: "We checked what we could of this file. Some of its steps are stored in the printer, where we can't see them.",
        ),
      if (result != null && _slicer.asksPrice)
        _Message(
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
          Row(children: [Expanded(child: ConstrainedBox(constraints: BoxConstraints(maxHeight: mostText), child: SingleChildScrollView(child: _resultText(context)))), const SizedBox(width: 8), ..._buttons()]),
          Align(
            alignment: Alignment.centerLeft,
            child: InkWell(
              key: const ValueKey('slicing-by'),
              onTap: _openAbout,
              child: Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Text('Slicing by ${_slicer.info?.engine ?? 'OrcaSlicer'}', style: _small(context))),
            ),
          ),
        ],
      ),
    );
  }

  Widget _resultText(BuildContext context) {
    final result = _slicer.result;
    final Widget child;
    if (_slicer.slicing) {
      child = Text(
        switch (_slicer.phase) {
          SlicePhase.sending => 'Sending the part…',
          SlicePhase.ordering => 'The server is checking the part…',
          SlicePhase.waiting => 'Waiting for the server…',
          _ => 'Slicing…',
        },
        key: const ValueKey('slice-progress'),
      );
    } else if (_slicer.misplaced.isNotEmpty) {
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

  List<Widget> _buttons() {
    if (_slicer.slicing) return [const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)), const SizedBox(width: 12), OutlinedButton(key: const ValueKey('cancel-slice'), onPressed: _cancelSlice, child: const Text('Cancel'))];
    final save = widget.saveFile ?? savePrintFile, share = widget.shareFile ?? sharePrintFile;
    if (_slicer.result != null && !_slicer.outOfDate) {
      return [
        if (canSharePrintFiles || widget.shareFile != null) ...[
          IconButton(key: const ValueKey('share'), tooltip: 'Share', onPressed: _slicer.canSave ? () => _keep(share) : null, icon: const Icon(Icons.share_outlined)),
          const SizedBox(width: 4),
        ],
        FilledButton(key: const ValueKey('save'), onPressed: _slicer.canSave ? () => _keep(save) : null, child: Text(_slicer.saving ? 'Fetching…' : 'Save')),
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

/// Keeps its height while [hold]: a number with one more digit, or a message, must not resize the plate under a finger that is dragging.
class _Steady extends SingleChildRenderObjectWidget {
  const _Steady({required this.hold, required super.child});

  final bool hold;

  @override
  _RenderSteady createRenderObject(BuildContext context) => _RenderSteady(hold);

  @override
  void updateRenderObject(BuildContext context, _RenderSteady renderObject) => renderObject.hold = hold;
}

class _RenderSteady extends RenderProxyBox {
  _RenderSteady(this._hold);

  bool _hold;
  double? _height;

  set hold(bool value) {
    if (value == _hold) return;
    _hold = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    child!.layout(_hold ? constraints.tighten(height: _height) : constraints, parentUsesSize: true);
    size = child!.size;
    _height = size.height;
  }
}

class _Card extends StatelessWidget {
  const _Card({super.key, required this.child, this.border, this.onTap});

  final Widget child;
  final Color? border;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(8), side: BorderSide(color: border ?? theme.dividerColor));
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      shape: shape,
      child: InkWell(
        customBorder: shape,
        onTap: onTap,
        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7), child: child),
      ),
    );
  }
}

/// A small box with a name and a value, to tap and change.
class _Choice extends StatelessWidget {
  const _Choice({super.key, required this.label, required this.value, required this.onTap, this.note, this.changed = false, this.level, this.onUnlock});

  final String label;
  final String value;
  final String? note;

  /// Marked with a dot: it is not as the profile has it.
  final bool changed;

  /// The worst warning it causes, marked with a colour and an icon.
  final WarningLevel? level;
  final VoidCallback onTap;

  /// Shows a padlock: the time slider leaves this alone until the padlock is tapped.
  final VoidCallback? onUnlock;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final small = TextStyle(fontSize: 11, color: scheme.onSurfaceVariant);
    final marked = level == null ? null : warningColor(context, level!);
    final box = Semantics(
      button: true,
      label: '$label, $value${changed ? ', changed' : ''}${level == null ? '' : ', ${level!.word}'}${note == null ? '' : '. $note'}',
      excludeSemantics: true,
      onTap: onTap,
      child: _Card(
        border: marked,
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Flexible(child: Text(label, style: small, maxLines: 1, overflow: TextOverflow.ellipsis)),
                if (changed) Padding(padding: const EdgeInsets.only(left: 4), child: Icon(Icons.circle, size: 6, color: scheme.primary)),
                if (level != null) Padding(padding: const EdgeInsets.only(left: 4), child: Icon(warningIcon(level!), size: 12, color: marked)),
                if (onUnlock != null) const SizedBox(width: 18),
              ],
            ),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: math.max(120, MediaQuery.sizeOf(context).width * 0.42)),
                child: Text(value, style: TextStyle(fontWeight: FontWeight.w600, color: level == WarningLevel.red ? marked : null), maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
            if (note != null) Text(note!, style: small, maxLines: 3, overflow: TextOverflow.ellipsis),
          ],
        ),
      ),
    );
    if (onUnlock == null) return box;
    return Stack(
      fit: StackFit.passthrough,
      children: [
        box,
        Positioned(
          top: 0,
          right: 0,
          child: Semantics(
            button: true,
            label: 'Unlock $label for the time slider',
            onTap: onUnlock,
            excludeSemantics: true,
            // Larger than it looks, for a finger.
            child: InkResponse(
              key: ValueKey('unlock-$label'),
              onTap: onUnlock,
              radius: 18,
              child: SizedBox.square(dimension: 38, child: Align(alignment: const Alignment(0.45, -0.6), child: Icon(Icons.lock, size: 14, color: scheme.primary))),
            ),
          ),
        ),
      ],
    );
  }
}

/// Something to know, in words, with what can be done about it.
class _Message extends StatelessWidget {
  const _Message({super.key, required this.text, this.bad = false, this.level, this.actions = const []});

  final String text;
  final bool bad;

  /// For a warning about the print, instead of [bad].
  final WarningLevel? level;
  final List<(String, VoidCallback)> actions;

  @override
  Widget build(BuildContext context) {
    final color = level != null ? warningColor(context, level!) : bad ? Theme.of(context).colorScheme.error : Theme.of(context).colorScheme.primary;
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.12), border: Border.all(color: color), borderRadius: BorderRadius.circular(8)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(level != null ? warningIcon(level!) : bad ? Icons.warning_amber : Icons.info_outline, size: 20, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(text, style: const TextStyle(fontSize: 13)),
                if (actions.isNotEmpty)
                  Wrap(
                    children: [
                      for (final (label, action) in actions)
                        TextButton(
                          style: TextButton.styleFrom(padding: const EdgeInsets.only(right: 16), minimumSize: const Size(0, 36), alignment: Alignment.centerLeft),
                          onPressed: action,
                          child: Text(label),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
