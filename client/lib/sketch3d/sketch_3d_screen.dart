import 'dart:async';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vector_math/vector_math_64.dart' show Vector2, Vector3;

import '../api/document_api_client.dart' show BodyMeshDto;
import '../api/sketch_3d_api.dart';
import '../didsa_logo_button.dart';
import '../layout/layout_mode.dart';
import '../sketch/sketch_screen.dart' show SketchReferenceSource, SketchScreen, kSketchEntryBodyOpacity;
import '../viewport3d/camera_sketch_view.dart';
import '../viewport3d/desktop_chrome.dart';
import '../viewport3d/keyboard_shortcuts.dart';
import '../viewport3d/part_viewport.dart';
import '../viewport3d/reference_planes.dart';
import '../viewport3d/render_mode.dart';
import '../viewport3d/sketch_geometry_3d.dart';
import '../viewport3d/space_cursor.dart';
import '../viewport3d/svg_icon.dart';
import '../viewport3d/view_preferences.dart';
import 'drawing.dart';
import 'geometry.dart';
import 'part_shapes.dart';
import 'points_csv.dart';
import 'proposal.dart';
import 'selection_bar.dart';
import 'sketch_3d_painter.dart';
import 'sketch_3d_preferences.dart';
import 'sketch_3d_session.dart';
import 'sketch_3d_state.dart';
import 'things.dart';
import 'view_fit.dart';

part 'sketch_3d_tools.dart';

/// How the 3D sketcher was left. A sketch that was cancelled is on the server as it was when it was opened.
enum Sketch3DLeft { kept, cancelled }

/// Draws one 3D sketch: the rules are in [Sketch3DSession] and `drawing.dart`, this is what the user sees and touches. The view shows the part
/// as it was before the sketch, which is all the sketch can follow.
class Sketch3DScreen extends StatefulWidget {
  const Sketch3DScreen({
    super.key,
    required this.api,
    required this.partId,
    required this.opened,
    this.title = '3D Sketch',
    this.snap = true,
    this.infer = true,
    this.slopeAsRatio = false,
    this.source,
    this.planes,
    this.featureTreeBuilder,
    this.newId,
    this.pickCsv = _pickCsv,
  });

  final Sketch3DApi api;
  final String partId;

  /// The bodies and the other sketches, as they were before this one: the feature tree hides and shows them.
  final SketchReferenceSource? source;

  /// The plane features in view that came before this sketch. Asked for at every change of [source].
  final List<PartPlane> Function()? planes;

  /// As [SketchScreen.featureTreeBuilder]: without it there is no button for the tree.
  final Widget Function(BuildContext context, VoidCallback onClose)? featureTreeBuilder;

  /// Asks for a file and gives what is in it. Null when the user changed their mind.
  final Future<List<int>?> Function() pickCsv;

  // Any file: Android does not know every CSV as one, and would grey it out.
  static Future<List<int>?> _pickCsv() async => (await FilePicker.pickFile(type: FileType.any))?.readAsBytes();

  final bool slopeAsRatio;

  /// The sketch as the server has it now.
  final Sketch3DAnswer opened;
  final String title;
  final bool snap;
  final bool infer;

  /// For tests.
  final String Function()? newId;

  @override
  State<Sketch3DScreen> createState() => Sketch3DScreenState();
}

class Sketch3DScreenState extends State<Sketch3DScreen> implements SpaceCursor {
  final GlobalKey<PartViewportState> _viewport = GlobalKey();

  @visibleForTesting
  late final Sketch3DSession session = Sketch3DSession(
    api: widget.api,
    partId: widget.partId,
    opened: widget.opened,
    onPart: _bodies.isNotEmpty,
    snap: widget.snap,
    infer: widget.infer,
    newId: widget.newId,
  )
    ..slopeAsRatio = widget.slopeAsRatio
    ..onFit = _goTo
    ..onFitPart = () => _viewport.currentState?.zoomToFit();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The words are for a mouse until a finger comes, or the other way round.
    if (session.view == null && LayoutModeScope.isDesktop(context)) session.drawing.pointing = Pointing.mouse;
    // Larger on a desktop, as the 2D sketcher's sizes are.
    session.barHeight = Sketch3DSelectionBar.height + 16;
    session.noteScale = MediaQuery.textScalerOf(context).scale(1) * (_desktop ? 1.15 : 1);
  }

  /// Leaving: the last calls are on their way.
  bool _leaving = false;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onDigitKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onDigitKey);
    _plusTapped?.cancel();
    session.dispose();
    super.dispose();
  }

  void _goTo(ViewFit to) => _viewport.currentState?.animateToFit(to);

  // The viewport's cursor.

  @override
  Listenable get changes => session;

  @override
  bool get turns => session.mode == Sketch3DMode.turn;

  @override
  void viewChanged(SketchView view) {
    final was = session.view;
    if (was != null && (view as CameraSketchView).sameAs(was)) return;
    session.viewChanged(view);
    // The viewport is being built just now.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (was == null) _firstLook();
      setState(() {});
    });
  }

  /// The whole sketch, or else the part, or else room to draw in.
  void _firstLook() {
    final to = session.drawing.state.points.isEmpty && _bodies.isNotEmpty ? null : session.pointer!.fit(always: true);
    if (to != null) {
      _viewport.currentState?.animateToFit(to, duration: Duration.zero);
    } else if (_bodies.isNotEmpty) {
      _viewport.currentState?.zoomToFit();
    }
  }

  @override
  void viewMovedByHand() => session.viewByHand = true;

  @override
  void fingerDown(double x, double y) => session.fingerDown(Vector2(x, y));

  @override
  void swiped(double dx, double dy, double x, double y) => session.swiped(dx, dy, Vector2(x, y));

  @override
  void mouseAt(double x, double y) => session.mouseAt(x, y);

  @override
  void mouseDown(double x, double y) => session.mouseDown(Vector2(x, y));

  @override
  void tapped(double x, double y) {
    if (!_leaving) session.tap(Vector2(x, y));
  }

  @override
  void released() => session.released();

  @override
  void interrupted() => session.interrupted();

  @override
  void fitAsked() => session.fitAll();

  @override
  Iterable<(Vector3, Vector3)> get drawn => session.pointer?.drawn ?? const [];

  Color get _ink =>
      ThemeData.estimateBrightnessForColor(colorFromHex(ViewPreferences.bgColourHex)) == Brightness.light ? const Color(0xFF1A1C1E) : Colors.white;

  @override
  CustomPainter get painter => Sketch3DPainter(session, ink: _ink);

  // Keys.

  /// The digits, as if on the pad. The other keys are in [_shortcuts].
  bool _onDigitKey(KeyEvent event) {
    if (event is KeyUpEvent || !mounted || _leaving || textInputHasFocus()) return false;
    // In Select a digit starts a size, and Backspace is Delete until one is open.
    if (session.mode != Sketch3DMode.draw && session.sizeToType == null) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed || keyboard.isAltPressed || keyboard.isMetaPressed) return false;
    final typed = event.logicalKey == LogicalKeyboardKey.backspace ? '<' : (event.character == ',' ? '.' : event.character);
    if (typed == null || typed.length != 1 || !'0123456789.<'.contains(typed) || typed == '<' && event.logicalKey != LogicalKeyboardKey.backspace) return false;
    if (typed == '<' && session.mode == Sketch3DMode.select && session.sizing == null) return false;
    session.key(typed);
    return true;
  }

  Map<CadShortcut, VoidCallback?> _shortcuts() {
    if (_leaving) return const {};
    final draw = session.mode == Sketch3DMode.draw, select = session.mode == Sketch3DMode.select, drawing = session.drawing;
    final sizing = session.sizing != null;
    // The arrows turn the view when there is no axis to choose.
    final locks = draw && (drawing.tool.aims || drawing.isDrawing && drawing.plane == null);
    VoidCallback? lock(int? axis) => locks ? () => session.set((d) => d.setLock(axis)) : null;
    void turn(double yaw, double pitch) => _viewport.currentState?.orbitByDegrees(yaw, pitch);
    return {
      CadShortcut.cancel: draw || session.tool != DrawTool.draw ? session.finishRun : (sizing ? session.cancelSize : session.clearSelection),
      CadShortcut.confirm: draw ? session.tap : (sizing ? session.setSizing : null),
      CadShortcut.undo: session.undo,
      CadShortcut.redo: session.redo,
      CadShortcut.delete: select && !(sizing && session.sizing!.isNew) ? _delete : null,
      CadShortcut.selectAll: select ? session.selectAll : null,
      CadShortcut.zoomToFit: session.fitAll,
      ..._toolShortcuts(),
      CadShortcut.sketch3DWalk: draw ? session.walk : null,
      CadShortcut.sketch3DPlane: draw && session.pointer != null ? session.nextPlane : null,
      CadShortcut.sketch3DOther: draw ? () => session.set((d) => d.toggleOther()) : null,
      CadShortcut.sketch3DSnap: _toggleSnap,
      CadShortcut.sketch3DLockX: lock(0),
      CadShortcut.sketch3DLockY: lock(1),
      CadShortcut.sketch3DLockZ: lock(2),
      CadShortcut.sketch3DUnlock: lock(null),
      CadShortcut.rotateLeft: () => turn(-kKeyboardOrbitDegrees, 0),
      CadShortcut.rotateRight: () => turn(kKeyboardOrbitDegrees, 0),
      CadShortcut.rotateUp: () => turn(0, -kKeyboardOrbitDegrees),
      CadShortcut.rotateDown: () => turn(0, kKeyboardOrbitDegrees),
      CadShortcut.help: () => unawaited(showCadShortcutSheet(context, _shortcuts().keys)),
    };
  }

  void _toggleSnap() => _switch((d) => d.toggleSnap());

  void _switch(void Function(Drawing drawing) how) {
    session.set(how);
    unawaited(Sketch3DPreferences.save(snap: session.drawing.snap, infer: session.drawing.infer));
  }

  // Leaving.

  Future<void> _leave() async {
    if (_leaving) return;
    setState(() => _leaving = true);
    final saved = await session.save();
    if (!mounted) return;
    if (saved) return Navigator.of(context).pop(Sketch3DLeft.kept);
    setState(() => _leaving = false);
    if (session.isInStep) return;
    final leave = await _ask('The server can not be reached', 'What you did last is not saved. If you leave now, it is lost.', yes: 'Leave', no: 'Stay');
    if (leave && mounted) Navigator.of(context).pop(Sketch3DLeft.kept);
  }

  Future<void> _cancel() async {
    if (_leaving) return;
    if (session.isChanged && !await _ask('Put the sketch back?', 'Everything you did since you opened it is lost.', yes: 'Put it back', no: 'Go on drawing')) return;
    if (!mounted) return;
    setState(() => _leaving = true);
    final done = await session.cancel();
    if (!mounted) return;
    if (done) return Navigator.of(context).pop(Sketch3DLeft.cancelled);
    setState(() => _leaving = false);
  }

  Future<bool> _ask(String title, String words, {required String yes, required String no}) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(words),
          actions: [
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(no)),
            FilledButton(onPressed: () => Navigator.of(context).pop(true), child: Text(yes)),
          ],
        ),
      ) ??
      false;

  // Points from a file.

  Future<void> _importCsv() async {
    final CsvPoints file;
    try {
      final bytes = await widget.pickCsv();
      if (bytes == null) return;
      file = pointsFromCsv(bytes);
    } on PointsCsvException catch (e) {
      return _sayNoCsv(e.message);
    } catch (_) {
      return _sayNoCsv('The file could not be read');
    }
    if (!mounted || _leaving) return;
    final points = file.points, choose = !file.areLines && points.length > 1, count = file.areLines ? points.length ~/ 2 : points.length;
    var join = choose, zUp = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (context, setState) {
        final shown = zUp ? fromZUp(points) : points, low = shown.first.clone(), high = shown.first.clone();
        for (final p in shown) {
          Vector3.min(low, p, low);
          Vector3.max(high, p, high);
        }
        final size = high - low;
        return AlertDialog(
          title: Text('$count ${file.areLines ? 'line' : 'point'}${count == 1 ? '' : 's'}'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('They reach over ${[for (var k = 0; k < 3; k++) '${axisNames[k]} ${plainNumber(size[k])}'].join(', ')} mm.', key: const ValueKey('sketch3d-csv-size')),
              if (choose)
                CheckboxListTile(
                    key: const ValueKey('sketch3d-csv-join'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Join them with lines, in the order of the file'),
                    value: join,
                    onChanged: (to) => setState(() => join = to!)),
              CheckboxListTile(
                  key: const ValueKey('sketch3d-csv-z-up'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Z is up in the file'),
                  subtitle: const Text('Here Y is up'),
                  value: zUp,
                  onChanged: (to) => setState(() => zUp = to!)),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
            FilledButton(key: const ValueKey('sketch3d-csv-add'), onPressed: () => Navigator.of(context).pop(true), child: const Text('Add')),
          ],
        );
      }),
    );
    if (ok == true && mounted && !_leaving) session.addPlaces(zUp ? fromZUp(points) : points, lines: file.joined(inOrder: join));
  }

  void _sayNoCsv(String why) {
    if (!mounted) return;
    unawaited(showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('No points were added'),
        content: Text('$why.'),
        actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('OK'))],
      ),
    ));
  }

  // What is on the screen. The frame is that of the 2D sketcher (`SketchScreen`).

  static const double _wideFrom = 720;

  bool get _desktop => LayoutModeScope.isDesktop(context);

  bool _treeOpen = false;
  double _treeWidth = 280;
  bool _partHidden = false;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_leave());
      },
      child: CadShortcutScope(
        bindings: _shortcuts,
        child: AbsorbPointer(
          absorbing: _leaving,
          child: ListenableBuilder(
            listenable: widget.source ?? const AlwaysStoppedAnimation(0),
            builder: (context, _) => Scaffold(
              appBar: PreferredSize(
                preferredSize: Size.fromHeight(_desktop ? kDesktopBarHeight : kToolbarHeight),
                child: _keyless(_live(_appBar)),
              ),
              body: SafeArea(
                child: LayoutBuilder(builder: (context, constraints) {
                  _showPart();
                  final wide = constraints.maxWidth >= _wideFrom;
                  final tree = widget.featureTreeBuilder;
                  final view = Expanded(child: _view());
                  return Column(children: [
                    if (_desktop) _keyless(_live(_ribbon)),
                    if (!wide) ...[
                      _keyless(_Row(children: [_modes()])),
                      view,
                      _keyless(_pad()),
                    ],
                    if (wide)
                      Expanded(
                        child: Row(children: [
                          if (_desktop && _treeOpen && tree != null)
                            DesktopLeftPane(
                              width: _treeWidth,
                              onResize: (by) => setState(() => _treeWidth = (_treeWidth + by).clamp(DesktopLeftPane.minWidth, DesktopLeftPane.maxWidth)),
                              child: tree(context, _toggleTree),
                            ),
                          view,
                          SizedBox(
                            width: 320,
                            child: Align(
                              alignment: Alignment.topCenter,
                              child: SingleChildScrollView(
                                child: _keyless(Column(children: [
                                  if (!_desktop) _Row(children: [_modes()]),
                                  _pad(),
                                ])),
                              ),
                            ),
                          ),
                        ]),
                      ),
                    if (_desktop) _live(_statusBar),
                  ]);
                }),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// No key is for a button here: Enter draws, and Tab changes the plane. The feature tree has text to type in.
  static Widget _keyless(Widget child) => ExcludeFocus(child: child);

  /// While a size is open, Backspace takes off a digit. The shortcuts hear it too.
  void _delete() {
    if (session.sizing != null && HardwareKeyboard.instance.isLogicalKeyPressed(LogicalKeyboardKey.backspace)) return;
    session.deleteSelection();
  }

  void _toggleTree() => setState(() => _treeOpen = !_treeOpen);

  /// Rebuilds [build] at every change of the session, and nothing else.
  Widget _live(Widget Function(BuildContext context) build) => ListenableBuilder(listenable: session, builder: (context, _) => build(context));

  bool get _isHeld => session.answer.freedoms == 0;

  Widget _appBar(BuildContext context) {
    final theme = Theme.of(context), colors = theme.colorScheme;
    Widget action(String key, String tooltip, Widget icon, VoidCallback? onPressed) => IconButton(
        key: ValueKey('sketch3d-$key'), padding: const EdgeInsets.symmetric(horizontal: 4), tooltip: tooltip, icon: icon, onPressed: onPressed);
    Widget undo(bool on) => SvgIcon('assets/icons/sketchbar/sketchbar_undo.svg', size: 30, color: on ? colors.onSurface : theme.disabledColor);
    return AppBar(
      toolbarHeight: _desktop ? kDesktopBarHeight : null,
      leading: DidsaLogoButton(height: _desktop ? 24 : 32),
      leadingWidth: _desktop ? 84 : 100,
      centerTitle: false,
      title: Row(mainAxisSize: MainAxisSize.min, children: [
        if (session.drawing.state.lines.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: SvgIcon(_isHeld ? 'assets/icons/sketchbar/sketchbar_lock_full.svg' : 'assets/icons/sketchbar/sketchbar_lock_partial.svg',
                key: ValueKey(_isHeld ? 'sketch3d-held' : 'sketch3d-not-held'), size: 24, color: colors.onSurface),
          ),
        Flexible(child: Text(widget.title, overflow: TextOverflow.ellipsis, maxLines: 1)),
      ]),
      actions: [
        if (_desktop) TextButton.icon(key: const ValueKey('sketch3d-close'), onPressed: _leave, icon: const Icon(Icons.logout, size: 18), label: const Text('Exit Sketch')),
        action('undo', withShortcut('Undo', CadShortcut.undo), undo(session.canUndo), session.canUndo ? session.undo : null),
        action('redo', withShortcut('Redo', CadShortcut.redo), Transform.flip(flipX: true, child: undo(session.canRedo)), session.canRedo ? session.redo : null),
        if (session.mode == Sketch3DMode.select)
          action('select-all', withShortcut('Select all', CadShortcut.selectAll),
              SvgIcon('assets/icons/sketchbar/sketchbar_select_all.svg', size: 30, color: colors.onSurface), session.selectAll),
        PopupMenuButton<void>(
          key: const ValueKey('sketch3d-menu'),
          tooltip: 'More',
          padding: EdgeInsets.zero,
          itemBuilder: (context) => [
            PopupMenuItem(key: const ValueKey('sketch3d-csv'), onTap: () => unawaited(_importCsv()), child: const Text('Points or lines from a CSV file')),
            PopupMenuItem(key: const ValueKey('sketch3d-cancel'), onTap: () => unawaited(_cancel()), child: const Text('Cancel: put the sketch back')),
          ],
        ),
      ],
    );
  }

  static const Map<Sketch3DMode, (String, String)> _modeNames = {
    Sketch3DMode.draw: ('Draw', 'assets/icons/sketch_tools/sketch_tool_line.svg'),
    Sketch3DMode.select: ('Select', 'assets/icons/viewport/viewport_selection_mode.svg'),
    Sketch3DMode.turn: ('Turn', 'assets/icons/viewport/viewport_orbit_mode.svg'),
  };

  Widget _modes() => _live((context) => Row(mainAxisSize: MainAxisSize.min, children: [
        for (final MapEntry(key: mode, value: (name, _)) in _modeNames.entries)
          // While a tool is open it has the place of Draw, to come back to from Turn.
          _Key(mode == Sketch3DMode.draw ? session.tool.words : name,
              key: ValueKey('sketch3d-mode-${mode.name}'), on: session.mode == mode, onTap: () => session.mode = mode),
      ]));

  Widget _ribbon(BuildContext context) {
    final drawing = session.drawing, construction = session.mode == Sketch3DMode.select ? session.isConstruction : null;
    return DesktopRibbon(
      selectedId: 'sketch3d',
      onSelect: (_) {},
      showTabStrip: false,
      tabs: [
        RibbonTabData(id: 'sketch3d', label: '3D Sketch', groups: [
          RibbonGroup([
            for (final MapEntry(key: mode, value: (name, svg)) in _modeNames.entries)
              RibbonCommand(
                  label: name,
                  svg: svg,
                  selected: session.mode == mode && !(_inTool && mode == Sketch3DMode.draw),
                  onPressed: mode == Sketch3DMode.draw ? session.draw : () => session.mode = mode),
          ]),
          RibbonGroup(_toolCommands()),
          RibbonGroup([
            RibbonCommand(
                label: 'Snap',
                icon: drawing.snap ? _snapOn : _snapOff,
                tooltip: _snapWords,
                shortcut: kCadShortcuts[CadShortcut.sketch3DSnap]!.keys,
                selected: drawing.snap,
                onPressed: _toggleSnap),
            RibbonCommand(label: 'Infer', icon: drawing.infer ? Icons.link : Icons.link_off, tooltip: _inferWords, selected: drawing.infer, onPressed: _toggleInfer),
            RibbonCommand(label: 'CSV', icon: Icons.upload_file, tooltip: 'Points or lines from a CSV file', onPressed: () => unawaited(_importCsv())),
          ]),
          RibbonGroup([
            RibbonCommand(
                label: 'Construct',
                icon: Icons.format_line_spacing,
                tooltip: 'Make the selected lines construction lines (or back)',
                selected: construction ?? false,
                onPressed: construction == null ? null : session.toggleConstruction),
            RibbonCommand(
                label: 'Delete',
                svg: 'assets/icons/ribbon/ribbon_delete.svg',
                shortcut: kCadShortcuts[CadShortcut.delete]!.keys,
                onPressed: session.mode == Sketch3DMode.select && session.canDelete ? session.deleteSelection : null),
          ]),
          RibbonGroup([
            RibbonCommand(
                label: 'Zoom to fit',
                svg: 'assets/icons/dimbar/dimbar_zoom_to_fit.svg',
                shortcut: kCadShortcuts[CadShortcut.zoomToFit]!.keys,
                onPressed: session.fitAll),
            if (_hasPart) RibbonCommand(label: 'Part', svg: _partIcon, tooltip: _partWords, selected: !_partHidden, onPressed: _togglePart),
            if (widget.featureTreeBuilder != null)
              RibbonCommand(label: 'Tree', svg: 'assets/icons/feature/feature_tree.svg', tooltip: 'Feature tree', selected: _treeOpen, onPressed: _toggleTree),
          ]),
        ]),
      ],
    );
  }

  Widget _statusBar(BuildContext context) {
    final chosen = session.mode == Sketch3DMode.select ? session.drawing.selection.length : 0, free = session.answer.freedoms;
    return DesktopStatusBar(
      left: [session.mode == Sketch3DMode.draw ? session.tool.words : _modeNames[session.mode]!.$1, if (chosen > 0) '$chosen selected'],
      right: [if (session.drawing.state.lines.isNotEmpty) _isHeld ? 'Fully constrained' : 'Under-constrained: $free ${free == 1 ? 'way' : 'ways'} to move'],
    );
  }

  // The switches: round buttons over the view, or the ribbon.

  static const IconData _snapOn = Icons.grid_4x4, _snapOff = Icons.grid_off;
  String get _snapWords => session.drawing.snap ? 'Snap on: round lengths' : 'Snap off';
  String get _inferWords => session.drawing.infer ? 'Infer on: what the cursor catches is kept' : 'Infer off: only what you type is kept';
  void _toggleInfer() => _switch((d) => d.toggleInfer());

  bool get _hasPart => _bodies.isNotEmpty || _otherSketches.isNotEmpty;
  String get _partIcon => _partHidden ? 'assets/icons/sketchbar/sketchbar_show_reference_body.svg' : 'assets/icons/sketchbar/sketchbar_hide_reference_body.svg';
  String get _partWords => _partHidden ? 'Show the part' : 'Hide the part';
  void _togglePart() => setState(() => _partHidden = !_partHidden);

  /// The bodies [_shapes] is of.
  List<BodyMeshDto> _shapesOf = const [];
  PartShapes _shapes = PartShapes.none;

  /// Only what is shown can be drawn on.
  void _showPart() {
    final bodies = _partHidden ? const <BodyMeshDto>[] : _bodies;
    if (!identical(bodies, _shapesOf)) _shapes = PartShapes([for (final b in _shapesOf = bodies) if (b.source == 'computed') b]);
    session.showPart(_shapes, _partHidden ? const [] : widget.planes?.call() ?? const []);
  }

  List<BodyMeshDto> get _bodies => widget.source?.bodies ?? const [];
  Map<String, SketchGeometry3D> get _otherSketches => widget.source?.otherSketchGeometries ?? const {};

  /// A round button over the view. [on]: a switch that is on; null for one that is no switch.
  Widget _round(String key, String tooltip, Widget icon, VoidCallback onPressed, {bool? on}) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: FloatingActionButton.small(
        key: ValueKey('sketch3d-$key'),
        heroTag: 'sketch3d-$key',
        tooltip: tooltip,
        backgroundColor: switch (on) { null => null, true => colors.primary, false => colors.surfaceContainerHighest },
        foregroundColor: switch (on) { null => null, true => colors.onPrimary, false => colors.onSurfaceVariant },
        onPressed: onPressed,
        child: icon,
      ),
    );
  }

  Widget _leftButtons(BuildContext context) {
    final drawing = session.drawing;
    return Column(children: [
      if (widget.featureTreeBuilder != null)
        _round('tree', 'Feature tree', const SvgIcon('assets/icons/feature/feature_tree.svg'), _toggleTree, on: _treeOpen ? true : null),
      if (session.mode == Sketch3DMode.draw) ...[
        _round('snap', _snapWords, Icon(drawing.snap ? _snapOn : _snapOff), _toggleSnap, on: drawing.snap),
        _round('infer', _inferWords, Icon(drawing.infer ? Icons.link : Icons.link_off), _toggleInfer, on: drawing.infer),
      ],
    ]);
  }

  Widget _rightButtons(BuildContext context) => Column(children: [
        _round('close', 'Exit Sketch', const SvgIcon('assets/icons/sketchbar/sketchbar_exit.svg', size: 30), _leave),
        _round('fit', withShortcut('Zoom to fit', CadShortcut.zoomToFit), const SvgIcon('assets/icons/dimbar/dimbar_zoom_to_fit.svg'), session.fitAll),
        if (_hasPart) _round('part', _partWords, SvgIcon(_partIcon, size: 30), _togglePart),
      ]);

  /// Along the axes, or on a plane.
  Widget _ways() => _live((context) {
        final drawing = session.drawing, plane = drawing.plane, draw = session.mode == Sketch3DMode.draw;
        VoidCallback? on(void Function() action) => draw && session.pointer != null && (!_inTool || drawing.tool.aims) ? action : null;
        if (session.tool == DrawTool.box) return _boxWays(draw);
        if (plane != null && !_inTool) {
          return _KeyRow([
            _Key('Axes', key: const ValueKey('sketch3d-axes'), onTap: on(() => session.set((d) => d.setPlane(null)))),
            for (final p in SketchPlane.main)
              _Key(p.name,
                  key: ValueKey('sketch3d-plane-${p.name}'),
                  on: identical(p, plane),
                  color: axisColors[p.axis!],
                  onTap: on(() => session.set((d) => d.setPlane(p)))),
            if (session.canPickPlane || plane.ref != null)
              _Key(plane.ref == null || session.pickingPlane ? 'Pick' : plane.ref!.faceRef != null ? 'Face' : 'Plane',
                  key: const ValueKey('sketch3d-plane-pick'),
                  on: session.pickingPlane || plane.ref != null,
                  onTap: on(() => session.pickingPlane = !session.pickingPlane)),
          ]);
        }
        return _KeyRow([
          _Key('Auto', key: const ValueKey('sketch3d-auto'), on: drawing.lock == null, onTap: on(() => session.set((d) => d.setLock(null)))),
          for (var k = 0; k < 3; k++)
            _Key(axisNames[k],
                key: ValueKey('sketch3d-lock-${axisNames[k]}'),
                on: drawing.lock == k,
                color: axisColors[k],
                onTap: on(() => session.set((d) => d.setLock(d.lock == k ? null : k)))),
          if (!_inTool) _Key('Plane', key: const ValueKey('sketch3d-plane'), onTap: on(session.togglePlane)),
        ]);
      });

  static final SketchPlaneBasis _startBasis = () {
    final v = FlatView(width: 1, height: 1, middle: blankFit(1, 1).middle, mmPerPixel: 1);
    return SketchPlaneBasis(
      origin: vm.Vector3.zero(),
      xAxis: vm.Vector3(v.right.x, v.right.y, v.right.z),
      yAxis: vm.Vector3(v.up.x, v.up.y, v.up.z),
      normal: vm.Vector3(v.back.x, v.back.y, v.back.z),
    );
  }();

  Widget _view() => Stack(children: [
        Positioned.fill(
          child: PartViewport(
            key: _viewport,
            bodies: _bodies,
            bodiesHidden: _partHidden,
            selectedPlane: null,
            onPlaneTap: (_) {},
            onBackgroundTap: () {},
            spaceCursor: this,
            sketchGeometries: _partHidden ? const {} : _otherSketches,
            hiddenReferencePlanes: kAllReferencePlanes,
            hiddenOriginItems: const {'origin', 'x', 'y', 'z'},
            renderMode: ViewportRenderMode.shadedWithEdges,
            bodyOpacity: kSketchEntryBodyOpacity,
            bgColourHex: ViewPreferences.bgColourHex,
            initialViewBasis: _startBasis,
            showResetViewButton: false,
            // The axes have their names in the drawing, and the switches are where it would be.
            showTriad: false,
          ),
        ),
        Positioned(left: _desktop ? 12 : 64, right: _desktop ? 12 : 64, top: 8, child: IgnorePointer(child: _live(_words))),
        if (!_desktop) ...[
          Positioned(left: 8, top: 8, child: _keyless(_live(_leftButtons))),
          Positioned(right: 8, top: 8, child: _keyless(_live(_rightButtons))),
        ],
        Positioned(left: 8, right: 8, bottom: 8, child: _keyless(_live(_below))),
        if (_treeOpen && !_desktop)
          if (widget.featureTreeBuilder case final tree?)
            Positioned.fill(
              child: TweenAnimationBuilder<double>(
                key: const ValueKey('sketch3d-tree-overlay'),
                tween: Tween(begin: -1, end: 0),
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
                builder: (context, dx, child) => FractionalTranslation(translation: Offset(dx, 0), child: child),
                child: tree(context, _toggleTree),
              ),
            ),
      ]);

  Widget _words(BuildContext context) {
    final look = session.look, theme = Theme.of(context).textTheme;
    final problems = {if (session.notice.isNotEmpty) session.notice, for (final w in session.answer.warnings) w.words};
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(look.says, key: const ValueKey('sketch3d-says'), style: theme.titleSmall?.copyWith(color: _ink)),
      if (look.keeps.isNotEmpty) Text(look.keeps, key: const ValueKey('sketch3d-keeps'), style: theme.bodySmall?.copyWith(color: _ink.withValues(alpha: 0.75))),
      for (final words in problems.take(3))
        Container(
          margin: const EdgeInsets.only(top: 6),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(color: Theme.of(context).colorScheme.errorContainer, borderRadius: BorderRadius.circular(6)),
          child: Text(words, style: theme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onErrorContainer)),
        ),
    ]);
  }

  /// What there is to choose now: for the line that is being drawn, or for what is selected.
  Widget _below(BuildContext context) {
    final drawing = session.drawing;
    switch (session.mode) {
      case Sketch3DMode.draw:
        final other = drawing.otherWords(session.look.proposal);
        return Padding(
          // Beside the round buttons, which come down this far in a small view.
          padding: EdgeInsets.symmetric(horizontal: _desktop ? 0 : 56),
          child: Wrap(spacing: 2, runSpacing: 4, children: [
            ..._toolKeys(),
            if (drawing.walked.isNotEmpty) _Key('Start here', key: const ValueKey('sketch3d-start-here'), onTap: session.startHere),
            if (other != null) _Key(other, key: const ValueKey('sketch3d-other'), onTap: () => session.set((d) => d.toggleOther())),
          ]),
        );
      case Sketch3DMode.select:
        return drawing.selection.isEmpty && session.blamed.isEmpty ? const SizedBox.shrink() : Sketch3DSelectionBar(session);
      case Sketch3DMode.turn:
        return const SizedBox.shrink();
    }
  }

  /// The numbers and the big buttons. It keeps its size and place in every mode.
  Widget _pad() => Padding(
        padding: const EdgeInsets.fromLTRB(6, 2, 6, 6),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          _ways(),
          _live(_boxes),
          for (final row in const [
            ['1', '2', '3', '4', '5', '<'],
            ['6', '7', '8', '9', '0', '.'],
          ])
            _live((context) => Row(children: [
                  for (final k in row)
                    Expanded(
                      child: _Key(k == '<' ? '' : k,
                          key: ValueKey('sketch3d-key-$k'),
                          icon: k == '<' ? Icons.backspace_outlined : null,
                          big: true,
                          onTap: session.mode == Sketch3DMode.draw && session.drawing.fields > 0 || session.sizeToType != null ? () => session.key(k) : null),
                    ),
                ])),
          _live((context) {
            final draw = session.mode == Sketch3DMode.draw, drawing = session.drawing.isDrawing;
            if (session.sizing != null) {
              return Row(children: [
                Expanded(flex: 4, child: _Key('Cancel', key: const ValueKey('sketch3d-size-cancel'), big: true, onTap: session.cancelSize)),
                Expanded(flex: 3, child: _Key('Set', key: const ValueKey('sketch3d-size-set'), big: true, on: true, onTap: session.setSizing)),
              ]);
            }
            if (_inTool) return _toolEnd();
            return Row(children: [
              // As the tick of the 2D line tool.
              Expanded(
                  flex: 2,
                  child: Tooltip(
                      message: 'Complete this profile and start a new one',
                      child: _Key('',
                          key: const ValueKey('sketch3d-done'),
                          asset: 'assets/icons/actions/action_finish.svg',
                          color: Theme.of(context).colorScheme.primary,
                          big: true,
                          onTap: draw && drawing ? session.finishRun : null))),
              Expanded(
                  flex: 5, child: _Key(drawing ? 'Line' : 'Start', key: const ValueKey('sketch3d-line'), big: true, on: draw, onTap: draw ? session.tap : null)),
            ]);
          }),
        ]),
      );

  /// What was typed, or else what the cursor shows.
  Widget _boxes(BuildContext context) {
    if (session.sizeToType case final z?) return _sizeBox(z);
    if (_inTool) return _toolBoxes();
    final drawing = session.drawing, next = session.look.proposal, two = drawing.hasTwoFields, acrossUp = drawing.acrossUp;
    String seen(double? v, [int digits = 1]) => v == null ? '' : plainNumber(v.abs(), digits);
    final values = next is! Proposal || drawing.base == null
        ? ('', '')
        : acrossUp
            ? (seen(next.across), seen(next.up))
            : (seen(next.length), seen(next.angle));
    Widget box(int i, String name, String value, String unit) => Expanded(
          child: _Box(
            key: ValueKey('sketch3d-box-$i'),
            name: name,
            typed: drawing.digits[i],
            seen: value,
            unit: unit,
            on: two && drawing.field == i,
            // A single box has the plus in it, and keeps the room free before it is there.
            end: drawing.isDrawing && !two ? _plusWidth : 0,
            onTap: two ? () => session.set((d) => d.setField(i)) : null,
          ),
        );
    final row = Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      box(0, acrossUp ? 'Across' : 'Length', values.$1, 'mm'),
      if (two) box(1, acrossUp ? 'Up' : 'Angle', values.$2, acrossUp ? 'mm' : '°'),
      if (two && drawing.isDrawing)
        SizedBox(
          width: _plusWidth,
          // Between two numbers is no time to change what they are: that is where the plus comes.
          child: drawing.hasDigits
              ? null
              : IconButton(
                  key: const ValueKey('sketch3d-swap'),
                  tooltip: acrossUp ? 'Type a length and an angle' : 'Type across and up',
                  icon: const Icon(Icons.swap_horiz),
                  onPressed: () {
                    if (!(_plusTapped?.isActive ?? false)) session.set((d) => d.swapFields());
                  }),
        ),
    ]);
    return SizedBox(
      height: 48,
      child: Stack(fit: StackFit.expand, children: [
        row,
        if (session.mode == Sketch3DMode.draw && drawing.isDrawing && drawing.hasDigits && !session.pickingPlane)
          Positioned(top: 0, bottom: 0, right: 0, width: _plusWidth, child: _plus()),
      ]),
    );
  }

  static const double _plusWidth = 52;

  /// Runs for a moment after the plus: the button that takes its place is not for the second tap of a double one.
  Timer? _plusTapped;

  void _tapPlus() {
    _plusTapped?.cancel();
    _plusTapped = Timer(const Duration(milliseconds: 600), () {});
    session.walk();
  }

  /// Moves on without drawing: 6000, plus, 1500 and Line make one sloping line.
  Widget _plus() => Tooltip(
        message: 'Add another distance before drawing',
        child: _Key('',
            key: const ValueKey('sketch3d-walk'), asset: 'assets/icons/viewport/viewport_add.svg', big: true, color: Theme.of(context).colorScheme.primary, onTap: _tapPlus),
      );

  /// The size that is being typed, or that typing would open.
  Widget _sizeBox(Sketch3DSize z) {
    final slope = z.kind == 'slope', ratio = slope && session.slopeAsRatio, typed = session.sizing?.digits ?? '';
    return SizedBox(
      height: 48,
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(
          child: _Box(
            key: const ValueKey('sketch3d-size-box'),
            name: ratio ? '${sizeName(z)}: 1 in' : sizeName(z),
            typed: typed,
            seen: plainNumber(ratio ? ratioOf(z.value) : z.value, 2),
            unit: ratio ? '' : (isAngle(z) ? '°' : 'mm'),
            on: session.sizing != null,
            onTap: () => session.startSize(z),
          ),
        ),
        if (slope)
          IconButton(
              key: const ValueKey('sketch3d-ratio'),
              tooltip: ratio ? 'Type degrees' : 'Type it as 1 in n',
              icon: const Icon(Icons.swap_horiz),
              onPressed: _toggleRatio),
      ]),
    );
  }

  void _toggleRatio() {
    session.slopeAsRatio = !session.slopeAsRatio;
    unawaited(Sketch3DPreferences.saveSlopeAsRatio(session.slopeAsRatio));
  }
}

/// Keys that share the width.
class _KeyRow extends StatelessWidget {
  const _KeyRow(this.keys);

  final List<Widget> keys;

  @override
  Widget build(BuildContext context) => Row(children: [for (final k in keys) Expanded(child: k)]);
}

class _Row extends StatelessWidget {
  const _Row({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2), child: Row(children: children));
}

/// A button as large as a finger. [on]: it is the one that is chosen, or a switch that is on.
class _Key extends StatelessWidget {
  const _Key(this.words, {super.key, this.icon, this.asset, this.on = false, this.big = false, this.color, required this.onTap});

  final String words;
  final IconData? icon;

  /// A picture of the app in place of [words].
  final String? asset;
  final bool on;
  final bool big;
  final Color? color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme, off = onTap == null;
    final front = (on ? colors.onPrimary : color ?? colors.onSurface).withValues(alpha: off ? 0.38 : 1);
    return Padding(
      padding: const EdgeInsets.all(2),
      child: Material(
        color: on ? (color ?? colors.primary).withValues(alpha: off ? 0.38 : 1) : colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Container(
            height: big ? 48 : 40,
            constraints: const BoxConstraints(minWidth: 44),
            padding: EdgeInsets.symmetric(horizontal: big ? 4 : 10),
            alignment: big ? Alignment.center : null,
            child: Center(
              widthFactor: 1,
              child: switch ((asset, icon)) {
                (final asset?, _) => SvgIcon(asset, color: front, size: 26),
                (_, final icon?) => Icon(icon, color: front, size: 20, semanticLabel: 'Delete the last digit'),
                _ => FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(words, maxLines: 1, style: TextStyle(color: front, fontWeight: FontWeight.w600, fontSize: big ? 17 : 14))),
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _Box extends StatelessWidget {
  const _Box({super.key, required this.name, required this.typed, required this.seen, required this.unit, required this.on, this.end = 0, this.onTap});

  final String name;
  final String typed;
  final String seen;
  final String unit;
  final bool on;

  /// Room kept free at the end.
  final double end;
  final VoidCallback? onTap;

  /// With large text the name gives way, not the number.
  double _nameRoom(BuildContext context, double all) {
    final forUnit = unit.isEmpty ? 0.0 : MediaQuery.textScalerOf(context).scale(24);
    return math.max(0, math.min(all * 0.6, all - 36 - forUnit));
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(2),
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: EdgeInsets.only(left: 10, right: 10 + end),
          decoration: BoxDecoration(
            border: Border.all(color: on || typed.isNotEmpty ? colors.primary : colors.outlineVariant, width: on ? 2 : 1),
            borderRadius: BorderRadius.circular(8),
          ),
          child: MediaQuery.withClampedTextScaling(maxScaleFactor: 1.5, child: LayoutBuilder(builder: (context, room) => Row(children: [
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: _nameRoom(context, room.maxWidth)),
              child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12)),
            ),
            Expanded(
              // Smaller where there is little room: a number that is cut off is a wrong one.
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  typed.isNotEmpty ? typed : seen,
                  maxLines: 1,
                  style: TextStyle(
                      fontSize: 17,
                      fontWeight: typed.isNotEmpty ? FontWeight.w700 : FontWeight.w400,
                      color: typed.isNotEmpty ? colors.onSurface : colors.onSurfaceVariant),
                ),
              ),
            ),
            if (unit.isNotEmpty) ...[
              const SizedBox(width: 4),
              Text(unit, style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12)),
            ],
          ]))),
        ),
      ),
    );
  }
}
