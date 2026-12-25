import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../api/document_api_client.dart' show BodyMeshDto;
import '../api/sketch_3d_api.dart';
import '../layout/layout_mode.dart';
import '../sketch/sketch_screen.dart' show kSketchEntryBodyOpacity;
import '../viewport3d/camera_sketch_view.dart';
import '../viewport3d/keyboard_shortcuts.dart';
import '../viewport3d/part_viewport.dart';
import '../viewport3d/reference_planes.dart';
import '../viewport3d/render_mode.dart';
import '../viewport3d/sketch_geometry_3d.dart';
import '../viewport3d/space_cursor.dart';
import '../viewport3d/view_preferences.dart';
import 'drawing.dart';
import 'geometry.dart';
import 'proposal.dart';
import 'sketch_3d_painter.dart';
import 'sketch_3d_preferences.dart';
import 'sketch_3d_session.dart';
import 'view_fit.dart';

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
    this.bodies = const [],
    this.otherSketches = const {},
    this.snap = true,
    this.infer = true,
    this.newId,
  });

  final Sketch3DApi api;
  final String partId;

  /// The sketch as the server has it now.
  final Sketch3DAnswer opened;
  final String title;
  final List<BodyMeshDto> bodies;
  final Map<String, SketchGeometry3D> otherSketches;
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
    onPart: widget.bodies.isNotEmpty,
    snap: widget.snap,
    infer: widget.infer,
    newId: widget.newId,
  )
    ..onFit = _goTo
    ..onFitPart = () => _viewport.currentState?.zoomToFit();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The words are for a mouse until a finger comes, or the other way round.
    if (session.view == null && LayoutModeScope.isDesktop(context)) session.drawing.pointing = Pointing.mouse;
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
    if (session.drawing.state.points.isEmpty && widget.bodies.isNotEmpty) {
      _viewport.currentState?.zoomToFit();
    } else {
      final to = session.pointer!.fit(always: true);
      if (to != null) _viewport.currentState?.animateToFit(to, duration: Duration.zero);
    }
  }

  @override
  void viewMovedByHand() => session.viewByHand = true;

  @override
  void fingerDown() => session.fingerDown();

  @override
  void swiped(double dx, double dy) => session.swiped(dx, dy);

  @override
  void mouseAt(double x, double y) => session.mouseAt(x, y);

  @override
  void tapped() {
    if (!_leaving) session.tap();
  }

  @override
  void fitAsked() => session.fitAll();

  Color get _ink =>
      ThemeData.estimateBrightnessForColor(colorFromHex(ViewPreferences.bgColourHex)) == Brightness.light ? const Color(0xFF1A1C1E) : Colors.white;

  @override
  CustomPainter get painter => Sketch3DPainter(session, ink: _ink);

  // Keys.

  /// The digits, as if on the pad. The other keys are in [_shortcuts].
  bool _onDigitKey(KeyEvent event) {
    if (event is KeyUpEvent || !mounted || _leaving || session.mode != Sketch3DMode.draw) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed || keyboard.isAltPressed || keyboard.isMetaPressed) return false;
    final typed = event.logicalKey == LogicalKeyboardKey.backspace ? '<' : (event.character == ',' ? '.' : event.character);
    if (typed == null || typed.length != 1 || !'0123456789.<'.contains(typed) || typed == '<' && event.logicalKey != LogicalKeyboardKey.backspace) return false;
    session.key(typed);
    return true;
  }

  Map<CadShortcut, VoidCallback?> _shortcuts() {
    if (_leaving) return const {};
    final draw = session.mode == Sketch3DMode.draw, drawing = session.drawing;
    // The arrows turn the view when there is no axis to choose.
    final locks = draw && drawing.isDrawing && drawing.plane == null;
    VoidCallback? lock(int? axis) => locks ? () => session.set((d) => d.setLock(axis)) : null;
    void turn(double yaw, double pitch) => _viewport.currentState?.orbitByDegrees(yaw, pitch);
    return {
      CadShortcut.cancel: draw ? session.finishRun : session.clearSelection,
      CadShortcut.confirm: draw ? session.tap : null,
      CadShortcut.undo: session.undo,
      CadShortcut.redo: session.redo,
      CadShortcut.delete: session.mode == Sketch3DMode.select ? session.deleteSelection : null,
      CadShortcut.zoomToFit: session.fitAll,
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

  // What is on the screen.

  static const double _wideFrom = 720;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_leave());
      },
      child: CadShortcutScope(
        bindings: _shortcuts,
        child: Scaffold(
          body: SafeArea(
            // No key is for a button here: Enter draws, and Tab changes the plane.
            child: ExcludeFocus(
              child: AbsorbPointer(
                absorbing: _leaving,
                child: LayoutBuilder(builder: (context, constraints) {
                  final wide = constraints.maxWidth >= _wideFrom;
                  final view = Expanded(child: _view());
                  return Column(children: [
                    _bar(wide),
                    if (!wide) ...[_Row(children: [_modes()]), view, _pad()],
                    if (wide)
                      Expanded(
                        child: Row(children: [
                          view,
                          SizedBox(width: 320, child: Align(alignment: Alignment.topCenter, child: SingleChildScrollView(child: _pad()))),
                        ]),
                      ),
                  ]);
                }),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Rebuilds [build] at every change of the session, and nothing else.
  Widget _live(Widget Function(BuildContext context) build) => ListenableBuilder(listenable: session, builder: (context, _) => build(context));

  Widget _bar(bool wide) => _live((context) => _Row(children: [
        IconButton(key: const ValueKey('sketch3d-cancel'), tooltip: 'Cancel: put the sketch back', icon: const Icon(Icons.close), onPressed: _cancel),
        if (wide) _modes(),
        Expanded(child: Text(widget.title, textAlign: TextAlign.center, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.titleMedium)),
        IconButton(
            key: const ValueKey('sketch3d-undo'),
            tooltip: withShortcut('Undo', CadShortcut.undo),
            icon: const Icon(Icons.undo),
            onPressed: session.canUndo ? session.undo : null),
        IconButton(
            key: const ValueKey('sketch3d-redo'),
            tooltip: withShortcut('Redo', CadShortcut.redo),
            icon: const Icon(Icons.redo),
            onPressed: session.canRedo ? session.redo : null),
        const SizedBox(width: 4),
        FilledButton.icon(
          key: const ValueKey('sketch3d-close'),
          onPressed: _leave,
          icon: _leaving ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.check),
          label: const Text('Close'),
        ),
      ]));

  Widget _modes() => _live((context) => Row(mainAxisSize: MainAxisSize.min, children: [
        for (final (mode, name) in const [(Sketch3DMode.draw, 'Draw'), (Sketch3DMode.select, 'Select'), (Sketch3DMode.turn, 'Turn')])
          _Key(name, key: ValueKey('sketch3d-mode-${mode.name}'), on: session.mode == mode, onTap: () => session.mode = mode),
      ]));

  /// Along the axes, or on a plane.
  Widget _ways() => _live((context) {
        final drawing = session.drawing, plane = drawing.plane, draw = session.mode == Sketch3DMode.draw;
        VoidCallback? on(void Function() action) => draw && session.pointer != null ? action : null;
        if (plane != null) {
          return _KeyRow([
            _Key('Axes', key: const ValueKey('sketch3d-axes'), onTap: on(() => session.set((d) => d.setPlane(null)))),
            for (final p in SketchPlane.main)
              _Key(p.name,
                  key: ValueKey('sketch3d-plane-${p.name}'),
                  on: identical(p, plane),
                  color: axisColors[p.axis!],
                  onTap: on(() => session.set((d) => d.setPlane(p)))),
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
          _Key('Plane', key: const ValueKey('sketch3d-plane'), onTap: on(session.togglePlane)),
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
            bodies: widget.bodies,
            selectedPlane: null,
            onPlaneTap: (_) {},
            onBackgroundTap: () {},
            spaceCursor: this,
            sketchGeometries: widget.otherSketches,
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
        Positioned(left: 12, right: 60, top: 8, child: IgnorePointer(child: _live(_words))),
        Positioned(
          right: 4,
          top: 4,
          child: IconButton(
              key: const ValueKey('sketch3d-fit'),
              tooltip: withShortcut('See all of it', CadShortcut.zoomToFit),
              icon: Icon(Icons.zoom_out_map, color: _ink),
              onPressed: session.fitAll),
        ),
        Positioned(left: 8, right: 8, bottom: 8, child: _live(_chips)),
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

  Widget _chips(BuildContext context) {
    final drawing = session.drawing;
    final other = session.mode == Sketch3DMode.draw ? drawing.otherWords(session.look.proposal) : null;
    return Wrap(spacing: 2, runSpacing: 4, children: [
      if (session.mode == Sketch3DMode.draw) ...[
        _Key('Snap', key: const ValueKey('sketch3d-snap'), on: drawing.snap, onTap: _toggleSnap),
        _Key('Infer', key: const ValueKey('sketch3d-infer'), on: drawing.infer, onTap: () => _switch((d) => d.toggleInfer())),
        if (drawing.walked.isNotEmpty) _Key('Start here', key: const ValueKey('sketch3d-start-here'), onTap: session.startHere),
        if (other != null) _Key(other, key: const ValueKey('sketch3d-other'), onTap: () => session.set((d) => d.toggleOther())),
      ],
      if (session.mode == Sketch3DMode.select && drawing.selection.isNotEmpty) ...[
        _Key('Delete', key: const ValueKey('sketch3d-delete'), onTap: session.deleteSelection),
        _Key('Select none', key: const ValueKey('sketch3d-select-none'), onTap: session.clearSelection),
      ],
    ]);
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
                          onTap: session.mode == Sketch3DMode.draw ? () => session.key(k) : null),
                    ),
                ])),
          _live((context) {
            final draw = session.mode == Sketch3DMode.draw, drawing = session.drawing.isDrawing;
            return Row(children: [
              Expanded(flex: 2, child: _Key('Done', key: const ValueKey('sketch3d-done'), big: true, onTap: draw && drawing ? session.finishRun : null)),
              Expanded(flex: 2, child: _Key('Walk', key: const ValueKey('sketch3d-walk'), big: true, onTap: draw && drawing ? session.walk : null)),
              Expanded(
                  flex: 3, child: _Key(drawing ? 'Line' : 'Start', key: const ValueKey('sketch3d-line'), big: true, on: draw, onTap: draw ? session.tap : null)),
            ]);
          }),
        ]),
      );

  /// What was typed, or else what the cursor shows.
  Widget _boxes(BuildContext context) {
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
            onTap: two ? () => session.set((d) => d.setField(i)) : null,
          ),
        );
    return SizedBox(
      height: 48,
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        box(0, acrossUp ? 'Across' : 'Length', values.$1, 'mm'),
        if (two) box(1, acrossUp ? 'Up' : 'Angle', values.$2, acrossUp ? 'mm' : '°'),
        if (two && drawing.isDrawing)
          IconButton(
              key: const ValueKey('sketch3d-swap'),
              tooltip: acrossUp ? 'Type a length and an angle' : 'Type across and up',
              icon: const Icon(Icons.swap_horiz),
              onPressed: () => session.set((d) => d.swapFields())),
      ]),
    );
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
  const _Key(this.words, {super.key, this.icon, this.on = false, this.big = false, this.color, required this.onTap});

  final String words;
  final IconData? icon;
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
              child: icon != null
                  ? Icon(icon, color: front, size: 20, semanticLabel: 'Delete the last digit')
                  : FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(words, maxLines: 1, style: TextStyle(color: front, fontWeight: FontWeight.w600, fontSize: big ? 17 : 14))),
            ),
          ),
        ),
      ),
    );
  }
}

class _Box extends StatelessWidget {
  const _Box({super.key, required this.name, required this.typed, required this.seen, required this.unit, required this.on, this.onTap});

  final String name;
  final String typed;
  final String seen;
  final String unit;
  final bool on;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(2),
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            border: Border.all(color: on || typed.isNotEmpty ? colors.primary : colors.outlineVariant, width: on ? 2 : 1),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(children: [
            Text(name, style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12)),
            Expanded(
              child: Text(
                typed.isNotEmpty ? typed : seen,
                textAlign: TextAlign.right,
                maxLines: 1,
                style: TextStyle(
                    fontSize: 17,
                    fontWeight: typed.isNotEmpty ? FontWeight.w700 : FontWeight.w400,
                    color: typed.isNotEmpty ? colors.onSurface : colors.onSurfaceVariant),
              ),
            ),
            const SizedBox(width: 4),
            Text(unit, style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12)),
          ]),
        ),
      ),
    );
  }
}
