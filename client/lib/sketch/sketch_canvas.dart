import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../api/dimension_label_placement.dart';
import '../api/sketch_api_client.dart';
import '../viewport3d/controls_preferences.dart';
import '../viewport3d/mouse_navigation.dart';
import '../viewport3d/triad.dart' show triadColorX, triadColorY, triadColorZ;
import '../viewport3d/keyboard_shortcuts.dart' show CadShortcut, withShortcut;
import 'angle_rays.dart';
import 'dimension_text.dart';
import 'dimension_types.dart';
import 'label_drag_resolver.dart';
import 'marquee_selection.dart';
import 'pattern_mirror_expansion.dart';
import 'plane_indicator.dart';
import 'sketch_controller.dart';
import 'sketch_viewport.dart';
import 'view_transform.dart';

/// The 2D sketch canvas: renders the cursor, Points, Lines, and the
/// snap-to-start indicator, and turns raw pointer events into the unified
/// cursor model (relative+scaled for touch, absolute 1:1 for a real mouse),
/// plus pan/zoom (pinch and two-finger drag on touch; scroll wheel and
/// right-click-drag on a mouse) that only ever adjusts [_viewport] - the
/// controller's cursor stays in sketch-space coordinates throughout, so it
/// is never "converted back" and is unaffected by how the view is panned
/// or zoomed.
class SketchCanvas extends StatefulWidget {
  final SketchController controller;

  /// The active Sketch plane's already-projected ghost wireframe (Stage 12
  /// item 9) - plain 2D coordinate pairs in this Sketch's own local space
  /// (see `projectMeshEdgesOntoPlane` in viewport3d/sketch_geometry_3d.dart,
  /// which computes these from the Part's mesh before this widget is ever
  /// built). Empty when there's no existing solid yet, or this isn't being
  /// opened from [PartScreen] at all.
  final List<((double, double), (double, double))> referenceGhostSegments;

  /// Sketcher-roadmap Phase 4.3 v1: [referenceGhostSegments]'s own pick
  /// targets - see [SketchScreen.referenceGhostVertices]'s own doc comment.
  final List<(String, int, double, double)> referenceGhostVertices;

  /// Sketcher-roadmap Phase 4.3 v2: the whole-edge analogue of
  /// [referenceGhostVertices] - see [SketchScreen.referenceGhostEdges]'s
  /// own doc comment.
  final List<(String, int, (double, double), (double, double))> referenceGhostEdges;

  /// Stage 12 item 9's Hide/Show Reference Body toggle - owned by
  /// [SketchScreen] (mirrors `PartScreen._referencePlanesHidden`'s pattern),
  /// just threaded through here for the painter to honor.
  final bool referenceBodyHidden;

  /// Stage 23f's View submenu toggle - owned by [SketchScreen], session-only
  /// (no persistence, unlike `viewport3d`'s `ViewPreferences`). Suppresses
  /// [_SketchPainter._paintDimensionOverlays] entirely when off; tap-to-select
  /// on a constraint label is left as-is (see [dimensionLabelAt]), since the
  /// brief only calls for hiding the rendering.
  final bool constraintLabelsVisible;

  /// Stage 23f's View submenu colour/transparency controls - also
  /// session-only, owned by [SketchScreen]. [defaultColor] matches the fixed
  /// background this painter always drew before Stage 23f.
  final Color canvasColor;
  final double canvasOpacity;

  /// On-device feedback: lets [SketchScreen] keep its shaded-body backdrop
  /// (behind this canvas, see `sketch_screen.dart`'s `_buildBaseLayer`)
  /// visually in sync with this canvas's own pan/zoom - fired (debounced,
  /// post-frame) whenever [SketchViewport]'s `panOffset`/`zoom` or this
  /// canvas's own render size actually changes. `panOffset`/`zoom` are
  /// [SketchViewport]'s own fields verbatim; `canvasSize` is this widget's
  /// current render size.
  final void Function(Offset panOffset, double zoom, Size canvasSize)? onViewportChanged;

  /// Desktop input D4: fired when a mouse right click ends without a drag.
  /// [hit] is the entity under it, already selected by the SOLIDWORKS rule
  /// ([SketchController.selectUnderCursorForContextMenu]), or null over
  /// empty canvas (or outside select mode); [globalPosition] is where the
  /// menu goes. Never fired for a touch.
  final void Function(SketchSelection? hit, Offset globalPosition)? onContextMenuRequested;

  static const Color defaultColor = Color(0xFFF2F2F2);

  const SketchCanvas({
    super.key,
    required this.controller,
    this.referenceGhostSegments = const [],
    this.referenceGhostVertices = const [],
    this.referenceGhostEdges = const [],
    this.referenceBodyHidden = false,
    this.constraintLabelsVisible = true,
    this.canvasColor = defaultColor,
    this.canvasOpacity = 1.0,
    this.onViewportChanged,
    this.onContextMenuRequested,
  });

  @override
  State<SketchCanvas> createState() => SketchCanvasState();
}

class SketchCanvasState extends State<SketchCanvas> with TickerProviderStateMixin {
  final SketchViewport _viewport = SketchViewport();

  /// Live touch pointers by id, for pinch-zoom/two-finger-pan - tracked
  /// separately from the single-finger cursor drag, which only applies
  /// while exactly one touch is active.
  final Map<int, Offset> _activeTouches = {};

  /// Desktop input D1: the kind of the last pointer seen. While it's a mouse
  /// the painted crosshair is skipped (the system cursor is already there -
  /// see [_canvasMouseCursor]); a touch brings it back.
  PointerDeviceKind? _lastPointerKind;

  /// Where the current middle/right mouse drag was pressed (the point a
  /// Shift+middle drag zooms toward) and what it last did - see
  /// `mouse_navigation.dart`. A 2D canvas has nothing to orbit, so the
  /// middle button's orbit pans here.
  Offset? _mouseNavAnchor;
  MouseNavAction? _mouseNavAction;

  /// Desktop input D4: whether the current middle/right press is the right
  /// button alone, and how far it has travelled - a right release under the
  /// tap slop is a click and asks for a context menu (a drag pans, D1).
  bool _mouseNavIsSecondary = false;

  /// Desktop input D5: whether the current press is the middle button alone - a click without a drag ends the chain being drawn, as Enter does.
  bool _mouseNavIsMiddle = false;
  double _mouseNavTravel = 0;

  /// Desktop input D2: a left mouse press on blank canvas in select mode,
  /// waiting to see whether it drags - past the tap threshold it becomes a
  /// box select straight away, with no long-press hold (that's for touch).
  Offset? _mouseMarqueeDownScreen;

  /// A left mouse press in select mode, waiting to see whether it drags an entity (past the tap threshold it grabs
  /// what is under the press); [_mouseGrabActive] once one is picked up, so releasing the button drops it.
  Offset? _mouseGrabDownScreen;
  bool _mouseGrabActive = false;

  /// A mouse press on a selected Text's handle, whose click waits for the release: taken at once it could clear the selection, and
  /// with it the handle that a drag was about to take.
  bool _mouseClickDeferred = false;

  /// Desktop input D2: a middle double-click zooms to fit (the Zoom to fit
  /// button).
  final MiddleDoubleClickDetector _middleDoubleClick = MiddleDoubleClickDetector();

  /// Whether the active marquee was started by a mouse: only then does its
  /// direction pick window or crossing, and Ctrl add to the selection.
  bool _marqueeByMouse = false;

  /// A mouse box dragged right to left is a crossing select (SOLIDWORKS /
  /// AutoCAD), drawn green; left to right is a window select, drawn blue.
  bool get _marqueeCrossing {
    final anchor = _longPressDownScreen;
    final current = _marqueeCurrentScreen;
    return _marqueeByMouse && anchor != null && current != null && current.dx < anchor.dx;
  }

  /// Desktop input D3: zoom to fit (F, a middle double-click) - what the
  /// Zoom to fit button does.
  void zoomToFit() {
    final size = _lastSize;
    if (size == null) return;
    setState(() => _viewport.zoomToFit(widget.controller.geometryBoundingBox, size));
  }

  void _noteDeviceKind(PointerDeviceKind kind) {
    if (_lastPointerKind == kind) return;
    setState(() => _lastPointerKind = kind);
  }

  /// The system cursor over the canvas: what a view drag is doing, else a
  /// crosshair for drawing and the arrow for selecting (the painted
  /// crosshair's green/red, as a shape).
  MouseCursor get _canvasMouseCursor {
    final navAction = _mouseNavAction;
    if (navAction != null) return mouseNavCursor(navAction == MouseNavAction.orbit ? MouseNavAction.pan : navAction);
    return widget.controller.mode == SketchMode.draw ? SystemMouseCursors.precise : SystemMouseCursors.basic;
  }

  /// Cumulative single-finger travel (pixels) since the touch that's about
  /// to end started - used to tell a tap (select gesture) apart from a
  /// cursor-drag. Reset whenever a fresh single-finger touch begins.
  double _singleTouchTravel = 0;

  /// Set once a second finger has touched down during the current gesture,
  /// so the tail end of a pinch (as fingers lift one by one) is never
  /// mistaken for a single tap.
  bool _multiTouchOccurred = false;

  /// How far (pixels) a single-finger touch may travel and still count as
  /// a tap rather than a drag.
  static const double _tapTravelThreshold = 10.0;

  /// Last values passed to [widget.onViewportChanged] - see
  /// [_notifyViewportChangedIfNeeded], which debounces against these so
  /// the callback only actually fires when something real changed, not on
  /// every unrelated rebuild (e.g. a constraint solve).
  Offset? _lastNotifiedPan;
  double? _lastNotifiedZoom;
  Size? _lastNotifiedSize;

  /// On-device feedback: notifies [widget.onViewportChanged] (if set)
  /// whenever this canvas's pan/zoom/size actually changed since the last
  /// notification - scheduled via [WidgetsBinding.addPostFrameCallback]
  /// rather than fired synchronously from [build], since the callback may
  /// itself call `setState` on a sibling widget (the shaded-body backdrop
  /// in `sketch_screen.dart`) that's already been built earlier in the
  /// same frame - doing that mid-build throws.
  void _notifyViewportChangedIfNeeded(Size size) {
    final onViewportChanged = widget.onViewportChanged;
    if (onViewportChanged == null) return;
    if (_lastNotifiedPan == _viewport.panOffset &&
        _lastNotifiedZoom == _viewport.zoom &&
        _lastNotifiedSize == size) {
      return;
    }
    _lastNotifiedPan = _viewport.panOffset;
    _lastNotifiedZoom = _viewport.zoom;
    _lastNotifiedSize = size;
    final pan = _viewport.panOffset;
    final zoom = _viewport.zoom;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      onViewportChanged(pan, zoom, size);
    });
  }

  /// The canvas's own render size, refreshed every [build] - read by
  /// [_onEdgePanTick], which runs independently of any pointer event so an
  /// RTS-style edge-pan keeps going even while the pointer itself sits
  /// still at the edge.
  Size? _lastSize;

  /// Last [SketchController.autoFitRequestToken] seen by [_maybeAutoFit] -
  /// compared against on every controller notification so a re-fit only
  /// fires the moment that token actually changes, not on every unrelated
  /// notification (a plain solve, a hover, ...).
  int? _lastAutoFitToken;

  /// How close (logical pixels) the cursor must sit to a canvas edge to
  /// trigger panning, and how fast (screen pixels/second) panning ramps up
  /// to at the very edge - both arbitrary, tuned for a comfortable RTS-style
  /// feel rather than derived from anything.
  static const double _edgePanMarginPixels = 48.0;
  static const double _edgePanMaxSpeed = 700.0;

  late final Ticker _edgePanTicker;
  Duration _lastTick = Duration.zero;

  /// Stage 15 item 3: the moment the cursor last actually moved (a non-zero
  /// pointer-hover/-move delta from the user - never [_onEdgePanTick]'s own
  /// re-anchoring call, which would otherwise keep the pan alive forever
  /// once started). Gates edge-pan so it only runs while the cursor is
  /// genuinely being held at the edge and moving, not just left sitting
  /// there - see [_edgePanIdleThreshold].
  DateTime? _lastCursorMoveTime;

  /// How long the cursor may sit without moving before edge-pan stops,
  /// per item 3.
  static const Duration _edgePanIdleThreshold = Duration(milliseconds: 150);

  /// Real touchscreens report pointer-move/-hover events with non-zero but
  /// imperceptible (sub-pixel sensor noise) deltas even while a finger or
  /// mouse sits still - left unfiltered (the previous `event.delta !=
  /// Offset.zero` check), that noise kept refreshing [_lastCursorMoveTime]
  /// indefinitely, so [_edgePanIdleThreshold] never elapsed and edge-pan
  /// kept running for a pointer that, to the user, was just sitting at the
  /// edge. Only a move whose distance from the last recorded raw pointer
  /// position exceeds this (logical pixels) counts as real movement - see
  /// [_refreshCursorMoveTimeIfMoved].
  static const double _edgePanMoveThreshold = 1.5;

  /// The last raw pointer position seen by [_refreshCursorMoveTimeIfMoved],
  /// compared against each new event's position to detect real movement.
  /// Deliberately the event's own screen position, not the controller's
  /// (transformed/scaled, relative-for-touch) cursor position, and not
  /// `event.delta` - which is exactly what carries the sensor noise
  /// [_edgePanMoveThreshold] exists to filter out.
  Offset? _lastPointerPosition;

  /// Refreshes [_lastCursorMoveTime] only if [position] is more than
  /// [_edgePanMoveThreshold] from the last recorded raw pointer position -
  /// see that field's doc comment for why a plain non-zero-delta check
  /// isn't enough. Always updates [_lastPointerPosition], regardless of
  /// whether the threshold was cleared, so successive sub-threshold jitters
  /// don't silently accumulate into a false "real movement" later.
  void _refreshCursorMoveTimeIfMoved(Offset position) {
    final last = _lastPointerPosition;
    if (last == null || (position - last).distance > _edgePanMoveThreshold) {
      _lastCursorMoveTime = DateTime.now();
    }
    _lastPointerPosition = position;
  }

  /// Stage 23g: pending long-press timer started by [_maybeStartLongPress] -
  /// non-null only while waiting to see whether the pointer stays put for
  /// [_longPressDuration]; canceled (see [_cancelLongPress]) by excess
  /// travel, the pointer lifting first, or a second pointer touching down.
  Timer? _longPressTimer;

  /// How long a stationary press on empty canvas must hold before it grows
  /// into a marquee-select, per the brief - arbitrary, tuned to feel like a
  /// deliberate "long" press rather than an ordinary tap.
  static const Duration _longPressDuration = Duration(milliseconds: 500);

  /// The screen position the pending long-press (or, once it fires, the
  /// active marquee) started at - both one corner of the eventual marquee
  /// rectangle and the point compared against later pointer-move positions
  /// to cancel a long-press that moves too far before firing.
  Offset? _longPressDownScreen;

  /// Whether the swell-and-pop-then-marquee gesture is currently dragging -
  /// once true, [_handlePointerMove]/[_handlePointerEnd] divert entirely to
  /// marquee handling instead of the usual cursor-move/pan/tap dispatch.
  bool _marqueeActive = false;

  /// The live other corner of the marquee rectangle while [_marqueeActive] -
  /// null only in the instant between the long-press firing and the first
  /// subsequent pointer-move.
  Offset? _marqueeCurrentScreen;

  /// Drives the swell-and-pop circle shown at the long-press point the
  /// moment it fires. Requires the broader `TickerProviderStateMixin`
  /// (rather than the single-ticker variant used before Stage 23g) since it
  /// must coexist with [_edgePanTicker]'s own ticker.
  late final AnimationController _longPressPopController;
  late final Animation<double> _longPressPopRadius;
  late final Animation<double> _longPressPopOpacity;

  /// Screen position of the swell-and-pop circle - null whenever there's
  /// nothing to show, including once [_longPressPopController] finishes.
  Offset? _longPressPopCenter;

  @override
  void initState() {
    super.initState();
    _edgePanTicker = createTicker(_onEdgePanTick)..start();
    _longPressPopController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 350),
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed) {
          setState(() => _longPressPopCenter = null);
        }
      });
    _longPressPopRadius = Tween<double>(begin: 6, end: 26).animate(
      CurvedAnimation(parent: _longPressPopController, curve: Curves.easeOut),
    );
    _longPressPopOpacity = Tween<double>(begin: 0.6, end: 0.0).animate(
      CurvedAnimation(parent: _longPressPopController, curve: Curves.easeOut),
    );
    _lastAutoFitToken = widget.controller.autoFitRequestToken;
    widget.controller.addListener(_maybeAutoFit);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_maybeAutoFit);
    _edgePanTicker.dispose();
    _longPressPopController.dispose();
    _longPressTimer?.cancel();
    super.dispose();
  }

  /// Watches [SketchController.autoFitRequestToken] - bumped whenever
  /// confirming a dimension value just re-scaled the whole sketch (see that
  /// field's own doc comment) - and re-fits the view the same way tapping
  /// the "Zoom to fit" button does, so a sketch that just grew or shrank
  /// dramatically doesn't stay stuck at its old pan/zoom, showing one
  /// corner of a now-much-larger drawing or a speck in the middle of a
  /// now-much-smaller one. A no-op on every other controller notification
  /// (a plain solve, a hover, ...), which is most of them.
  void _maybeAutoFit() {
    final token = widget.controller.autoFitRequestToken;
    if (token == _lastAutoFitToken) return;
    _lastAutoFitToken = token;
    final size = _lastSize;
    if (size == null) return;
    setState(() => _viewport.zoomToFit(widget.controller.geometryBoundingBox, size));
  }

  /// Stage 23g: starts the long-press timer when [downScreen] (the
  /// pointer-down position that's already been confirmed the sketch's only
  /// active pointer) lands on blank canvas while in [SketchMode.select] -
  /// the only situation a long-press should grow into a marquee-select
  /// rather than being left to the existing tap/pan/entity-drag handling.
  /// No-op otherwise, so e.g. a long-press on an existing Point still just
  /// behaves like an ordinary press-and-hold (no special gesture fires).
  void _maybeStartLongPress(Offset downScreen, ViewTransform transform) {
    if (!_marqueeMayStartAt(downScreen, transform)) return;
    _longPressDownScreen = downScreen;
    _longPressTimer?.cancel();
    _longPressTimer = Timer(_longPressDuration, () => _startMarquee(downScreen));
  }

  /// Whether a press at [downScreen] may grow into a marquee: select mode,
  /// nothing grabbed, and blank canvas under the press.
  bool _marqueeMayStartAt(Offset downScreen, ViewTransform transform, {bool byMouse = false}) {
    final controller = widget.controller;
    if (controller.mode != SketchMode.select) return false;
    // A mouse press on a dimension label is the start of a label drag (see [_tryGrabAtCursor]), not of a box select.
    if (byMouse && dimensionLabelAt(controller, transform, downScreen, _ghostHitRadiusPixels) != null) return false;
    // A marquee-select starting while something's grabbed via drag mode
    // would be a confusing second gesture layered on top of the first - a
    // stationary press elsewhere on the canvas while repositioning a
    // grabbed Point/Line should just be part of that swipe, not grow into
    // a marquee.
    if (controller.isEntityGrabbed) return false;
    final coord = transform.screenToSketch(downScreen.dx, downScreen.dy);
    final hitRadius = controller.hitRadiusForPixelsPerUnit(transform.pixelsPerUnit);
    return !controller.hasEntityNear(coord.x, coord.y, hitRadius);
  }

  /// Fires once [_longPressDuration] elapses without the pointer traveling
  /// far enough to cancel - shows the swell-and-pop circle and switches the
  /// gesture state machine over to marquee-drag mode.
  ///
  /// Desktop input D2: a mouse drag ([byMouse]) starts one straight away and
  /// skips the pop - there was no hold to announce.
  void _startMarquee(Offset downScreen, {bool byMouse = false}) {
    _longPressTimer = null;
    setState(() {
      _marqueeActive = true;
      _marqueeByMouse = byMouse;
      _longPressDownScreen = downScreen;
      _marqueeCurrentScreen = downScreen;
      if (!byMouse) _longPressPopCenter = downScreen;
    });
    if (!byMouse) _longPressPopController.forward(from: 0);
  }

  /// Cancels a pending (not yet fired) long-press timer - does not affect
  /// an already-active marquee, which only ends via [_endMarquee].
  void _cancelLongPress() {
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _longPressDownScreen = null;
  }

  /// Ends the active marquee on pointer-up/-cancel: selects every entity
  /// fully inside the box spanned by [_longPressDownScreen] and
  /// [_marqueeCurrentScreen] (both screen-space, converted to sketch space
  /// here since [SketchController.selectInRect] only knows sketch
  /// coordinates) via [SketchController.selectInRect], then resets all
  /// marquee state. A long-press that never actually dragged (so both
  /// corners coincide) simply selects nothing, same as a deselecting tap.
  void _endMarquee(ViewTransform transform) {
    final anchor = _longPressDownScreen;
    final current = _marqueeCurrentScreen;
    _marqueeActive = false;
    _longPressDownScreen = null;
    _marqueeCurrentScreen = null;
    if (anchor == null || current == null) return;
    final anchorSketch = transform.screenToSketch(anchor.dx, anchor.dy);
    final currentSketch = transform.screenToSketch(current.dx, current.dy);
    final rect = Rect.fromPoints(
      Offset(anchorSketch.x, anchorSketch.y),
      Offset(currentSketch.x, currentSketch.y),
    );
    // Desktop input D2: a mouse box's direction picks window or crossing,
    // and Ctrl adds; a touch marquee is a replacing window select as before.
    final byMouse = _marqueeByMouse;
    _marqueeByMouse = false;
    widget.controller.selectInRect(
      rect,
      crossing: byMouse && current.dx < anchor.dx,
      additive: byMouse && mouseBoxSelectIsAdditive(),
    );
  }

  /// Runs every frame regardless of pointer activity: if the cursor's
  /// current on-screen position sits within [_edgePanMarginPixels] of an
  /// edge, pans [_viewport] in that direction and then re-anchors the
  /// controller's cursor to the exact same screen position under the new
  /// transform. That re-anchoring is what makes this feel like a real RTS
  /// edge-pan rather than a one-off nudge: a real mouse that hasn't moved
  /// fires no further hover events, so without it the cursor's *sketch*
  /// coordinates would stay fixed while the view pans underneath, sliding
  /// the rendered cursor back toward the center and stopping the pan after
  /// one frame; pinning it to the same screen pixel keeps it sitting in the
  /// margin for as long as the pointer actually stays there, exactly like a
  /// real cursor held at a game window's edge. Skipped during an active
  /// pinch gesture, so it never fights [_applyPinchPan] over [_viewport].
  void _onEdgePanTick(Duration elapsed) {
    final size = _lastSize;
    final dt = (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;
    if (size == null || dt <= 0 || dt > 0.25) return;
    if (_activeTouches.length >= 2) return;
    // On-device feedback ("RTS style panning is no longer working... when
    // using drag/drop this restricts where I can move entities as the
    // invisible cursor gets stuck at the edge"): an earlier "bug fix round"
    // added a blanket `if (isEntityGrabbed) return` here, reasoning that
    // while something's grabbed via drag mode, the cursor is hidden (see
    // _SketchPainter's isCursorVisible check) but its screen position
    // doesn't stop existing - so a *stale* position sitting near an edge
    // from an earlier move could keep firing edge-pan every tick,
    // scrolling the view out from under a drag the user never asked to pan
    // during. That reasoning is already fully covered by the idle-
    // threshold check right below (a stale position, by definition, hasn't
    // moved recently, so it already fails that check and never fires) -
    // the isEntityGrabbed gate was strictly redundant for the stale case
    // it was meant to fix, and wrongly also blocked the *legitimate* case:
    // actively dragging an entity toward the edge, where the cursor *is*
    // moving every tick and edge-pan is exactly what should let the drag
    // keep going past the current viewport bounds.
    final lastMove = _lastCursorMoveTime;
    if (lastMove == null || DateTime.now().difference(lastMove) >= _edgePanIdleThreshold) return;

    final transform = _viewport.transformFor(size);
    final cursorScreen = transform.sketchToScreen(widget.controller.cursorX, widget.controller.cursorY);

    final dx = _edgePanAxisDelta(cursorScreen.dx, size.width, dt);
    final dy = _edgePanAxisDelta(cursorScreen.dy, size.height, dt);
    if (dx == 0 && dy == 0) return;

    setState(() => _viewport.panByScreenDelta(Offset(dx, dy)));
    widget.controller.moveCursorAbsoluteScreen(cursorScreen, _viewport.transformFor(size));
  }

  /// How far (screen pixels) to pan this tick along one axis, given the
  /// cursor's [position] along that axis and the canvas's [extent] - 0 if
  /// the cursor isn't within [_edgePanMarginPixels] of either edge. Speed
  /// ramps up linearly the deeper the cursor sits into the margin, capped
  /// at [_edgePanMaxSpeed] right at the boundary. The sign points the
  /// *content* opposite the cursor's edge (so the camera moves toward
  /// it, revealing more space in that direction) - same convention as
  /// [_handlePointerMove]'s right-click-drag pan.
  double _edgePanAxisDelta(double position, double extent, double dt) {
    if (position < _edgePanMarginPixels) {
      final depth = (_edgePanMarginPixels - position).clamp(0.0, _edgePanMarginPixels);
      return _edgePanMaxSpeed * (depth / _edgePanMarginPixels) * dt;
    }
    if (position > extent - _edgePanMarginPixels) {
      final depth = (position - (extent - _edgePanMarginPixels)).clamp(0.0, _edgePanMarginPixels);
      return -_edgePanMaxSpeed * (depth / _edgePanMarginPixels) * dt;
    }
    return 0;
  }

  void _handlePointerHover(PointerHoverEvent event, ViewTransform transform) {
    // Hover events only fire for a mouse with no buttons pressed - real
    // mouse movement drives the cursor directly, 1:1.
    if (event.kind != PointerDeviceKind.mouse) return;
    _noteDeviceKind(event.kind);
    _refreshCursorMoveTimeIfMoved(event.localPosition);
    widget.controller.moveCursorAbsoluteScreen(event.localPosition, transform);
    // Drag-mode's "swipe to move" for a mouse: since a grab/drop is two
    // separate clicks (see _dispatchTap's drag-mode branch), the mouse
    // button is *up* while repositioning a grabbed entity - exactly what
    // fires hover events, not pointer-move. See _handlePointerMove's mirror
    // of this for the button-held case (a literal click-and-drag also
    // works, not just click-move-click).
    _feedMouseSwipeToGrabbedEntity(event, transform);
  }

  /// Feeds a mouse swipe (hover or button-held move, both carry a screen
  /// position + delta) to whatever's currently grabbed via drag mode - a
  /// Point/Line/Constraint-label (see [SketchController.isEntityGrabbed]).
  /// A label's offset lives in screen space (see
  /// [SketchController.updateLabelDrag]'s doc comment for why), so it's fed
  /// [event]'s own delta directly; a Point/Line tracks an absolute cursor
  /// position instead, so its update converts [event]'s screen position
  /// through [transform]. No-op if nothing's grabbed.
  void _feedMouseSwipeToGrabbedEntity(PointerEvent event, ViewTransform transform) {
    final controller = widget.controller;
    if (!controller.isEntityGrabbed) return;
    final labelId = controller.draggingLabelId;
    if (labelId != null && !controller.labelUsesPlacement(labelId)) {
      controller.updateLabelDrag(event.delta, transform.pixelsPerUnit);
      return;
    }
    final coord = transform.screenToSketch(event.localPosition.dx, event.localPosition.dy);
    controller.updateGrabbedPosition(coord.x, coord.y);
  }

  /// Trackpad-style dispatch point for "what does a click do right now":
  /// always commits at the controller's own persistent [cursorX]/[cursorY]
  /// (the on-canvas crosshair), never at the literal screen location of the
  /// pointer-down/up that triggered the click - same as a laptop trackpad,
  /// where swiping moves the cursor and tapping clicks wherever the cursor
  /// already sits, even if the tap itself lands elsewhere on the pad. In
  /// [SketchMode.dimension], a click on an already rendered ghost's label
  /// either opens its inline value input or - if a different ghost's input
  /// is already open - cancels that edit; any other click (every other
  /// mode, or a dimension-mode click that misses every ghost) goes to
  /// [SketchController.handleCanvasTap].
  void _dispatchTap(ViewTransform transform) {
    final controller = widget.controller;
    final cursorScreen = transform.sketchToScreen(controller.cursorX, controller.cursorY);
    if (controller.dragLogEnabled) {
      // ignore: avoid_print
      print('[SketchDrag] tap: mode=${controller.mode.name} dragMode=${controller.dragModeEnabled} grabbed=${controller.isEntityGrabbed} '
          'cursor=(${controller.cursorX.toStringAsFixed(2)}, ${controller.cursorY.toStringAsFixed(2)})');
    }
    if (controller.mode == SketchMode.dimension && controller.activeGhostKey != null) {
      // The value editor is open on the dropped dimension: a click on its label keeps it, anywhere else goes back to the live preview.
      // (With no editor open, a click that is not on an entity drops the previewed dimension - see
      // [SketchController.dropPendingDimension], reached through [SketchController.handleCanvasTap] below.)
      if (_ghostKeyAt(controller, transform, cursorScreen) != controller.activeGhostKey) {
        controller.cancelGhostEdit();
      }
      return;
    }
    // Reference-identity overhaul: while re-attaching a lost / potentially-moved reference, the next tap on a ghost corner IS the replacement pick
    // (see SketchController.beginReattach); a tap anywhere else does nothing (the banner's Cancel leaves the mode).
    if (controller.isReattaching) {
      // A circle's centre is re-attached by picking the replacement circular EDGE; every other reference by picking a corner.
      final picked = controller.reattachWantsEdge ? _referenceGhostEdgeAt(transform, cursorScreen) : _referenceGhostVertexAt(transform, cursorScreen);
      if (picked != null) unawaited(controller.reattachTo(picked.$1, picked.$2));
      return;
    }
    final implicitReference = controller.mode == SketchMode.select || controller.mode == SketchMode.draw;
    if (controller.mode == SketchMode.dimension || controller.mode == SketchMode.convert || implicitReference) {
      // Sketcher-roadmap Phase 4.3 v1 / Phase 9 v2: only reachable once a
      // tap misses every real ghost/value-editor (dimension mode only -
      // convert mode has no ghost-value-editor of its own), and (see
      // hasEntityNear below) every real sketch entity too - the reference
      // body's own ghost geometry is a backdrop, so it never steals a tap
      // real geometry would otherwise have won. [SketchMode.convert] picks
      // via [SketchController.stageConvertVertex]/[stageConvertEdge]
      // instead of [pickReferenceGhostVertex]/[pickReferenceGhostEdge] -
      // same ghost hit-testing, different controller call, since a
      // converted entity is real, editable geometry rather than a pinned
      // dimensioning reference. Convert Entities now stages a pick rather
      // than converting it immediately - [SketchController.
      // confirmConvertSelection] (the ribbon Tick) is what actually
      // materializes it.
      //
      // Reference-identity overhaul: select and every draw tool are
      // "implicit reference" modes too (the DIDSA-VR design table's rule):
      // aiming at a ghost corner / edge makes the pinned reference on
      // demand (SketchController.ensureReferencePoint / ensureReferenceEdge,
      // idempotent) and then carries on as if the user had tapped a real
      // Point / Line there - so a line, circle, rectangle... snaps to a body
      // corner and select / dimension can pick it, with no Convert mode,
      // Fix or Make Construction step first.
      final hitRadius = controller.hitRadiusForPixelsPerUnit(transform.pixelsPerUnit);
      if (!controller.hasEntityNear(controller.cursorX, controller.cursorY, hitRadius)) {
        final ghostVertex = _referenceGhostVertexAt(transform, cursorScreen);
        if (ghostVertex != null) {
          if (controller.mode == SketchMode.convert) {
            controller.stageConvertVertex(ghostVertex.$1, ghostVertex.$2);
          } else if (implicitReference) {
            unawaited(_tapOnReferenceVertex(controller, ghostVertex.$1, ghostVertex.$2, hitRadius));
          } else {
            controller.pickReferenceGhostVertex(ghostVertex.$1, ghostVertex.$2);
          }
          return;
        }
        // Sketcher-roadmap Phase 4.3 v2: only reached once a tap misses
        // every ghost vertex too - a vertex sits exactly at the end of
        // every edge that touches it, so checking edges second means a
        // corner tap always resolves to the (more specific) vertex pick,
        // never its ambiguous choice of two adjacent edges.
        //
        // A draw tool only snaps to corners (like the design table): a tap
        // that merely lands near a body edge while drawing must not litter
        // the sketch with reference lines, so draw falls through here.
        final ghostEdge = controller.mode == SketchMode.draw ? null : _referenceGhostEdgeAt(transform, cursorScreen);
        if (ghostEdge != null) {
          if (controller.mode == SketchMode.convert) {
            controller.stageConvertEdge(ghostEdge.$1, ghostEdge.$2);
          } else if (implicitReference) {
            unawaited(_tapOnReferenceEdge(controller, ghostEdge.$1, ghostEdge.$2, hitRadius));
          } else {
            controller.pickReferenceGhostEdge(ghostEdge.$1, ghostEdge.$2);
          }
          return;
        }
      }
    }
    // Drag-mode's pick-up/drop gesture: a tap while nothing is grabbed
    // picks up whichever Point/Line sits at the cursor; a tap while
    // something already is drops it. Checked ahead of normal select-mode
    // tap handling below, since a drop must always win over an ordinary
    // select-tap landing on the same spot. Movement between the two taps
    // (a "swipe", handled in _handlePointerMove/_handlePointerHover
    // whenever something is grabbed, regardless of which touch/click
    // gesture it's part of) is what actually repositions the grabbed
    // entity - see SketchController.updateGrabbedPosition.
    // A mouse drags by pressing and moving ([_tryGrabAtCursor] from the pointer-move handler, dropping on release), so
    // the toggle's click-to-grab and click-to-drop are for touch only.
    if (controller.mode == SketchMode.select &&
        controller.dragModeEnabled &&
        _lastPointerKind != PointerDeviceKind.mouse &&
        (!controller.isPickingTextPath || controller.isEntityGrabbed) &&
        _handleDragModeTap(controller, transform)) {
      return;
    }
    if (controller.mode == SketchMode.select && !controller.isPickingTextPath) {
      final constraintId = _constraintIdAt(controller, transform, cursorScreen);
      if (constraintId != null) {
        controller.selectConstraint(constraintId);
        return;
      }
    }
    final hitRadius = controller.hitRadiusForPixelsPerUnit(transform.pixelsPerUnit);
    controller.handleCanvasTap(controller.cursorX, controller.cursorY, hitRadius);
  }

  /// [_dispatchTap]'s implicit-reference path for a ghost corner: makes the pinned reference Point, moves the persistent cursor exactly onto it, and then
  /// lets the active tool handle the tap as if the user had tapped that real Point (every draw tool and select already snap to / pick an existing Point
  /// under the cursor).
  Future<void> _tapOnReferenceVertex(SketchController controller, String bodyId, int vertexIndex, double hitRadius) async {
    final pointId = await controller.ensureReferencePoint(bodyId, vertexIndex);
    final point = pointId == null ? null : controller.points[pointId];
    if (point == null) return;
    await controller.handleCanvasTap(point.x, point.y, hitRadius);
  }

  /// [_tapOnReferenceVertex]'s edge-shaped sibling, for select: picks the reference line (or arc / circle). (Draw tools only snap to corners and
  /// never reach this - see [_dispatchTap].)
  Future<void> _tapOnReferenceEdge(SketchController controller, String bodyId, int edgeIndex, double hitRadius) async {
    final aimedX = controller.cursorX;
    final aimedY = controller.cursorY;
    final selection = await controller.ensureReferenceEdge(bodyId, edgeIndex);
    if (selection == null) return;
    if (controller.mode == SketchMode.select) {
      controller.selectEntity(selection);
      return;
    }
    await controller.handleCanvasTap(aimedX, aimedY, hitRadius);
  }

  /// Sketcher-roadmap Phase 4.3 v1: the `(bodyId, vertexIndex)` of whichever
  /// [SketchCanvas.referenceGhostVertices] marker [screenPosition] landed
  /// on, or null if it missed all of them - mirrors [_ghostKeyAt]'s own
  /// hit-radius, but lives on this State (not as a top-level function like
  /// [_ghostKeyAt]) since ghost vertices are this widget's own prop, not
  /// something the controller knows about (see [SketchController.
  /// pickReferenceGhostVertex]'s own doc comment for why).
  (String, int)? _referenceGhostVertexAt(ViewTransform transform, Offset screenPosition) {
    for (final (bodyId, vertexIndex, x, y) in widget.referenceGhostVertices) {
      final vertexScreen = transform.sketchToScreen(x, y);
      if ((screenPosition - vertexScreen).distance <= _ghostHitRadiusPixels) {
        return (bodyId, vertexIndex);
      }
    }
    return null;
  }

  /// Sketcher-roadmap Phase 4.3 v2: [_referenceGhostVertexAt]'s whole-edge
  /// sibling - the `(bodyId, edgeIndex)` of whichever [SketchCanvas.
  /// referenceGhostEdges] segment [screenPosition] landed within
  /// [_ghostHitRadiusPixels] of, or null if it missed all of them. Only
  /// ever checked after [_referenceGhostVertexAt] has already missed (see
  /// [_dispatchTap]'s own comment).
  (String, int)? _referenceGhostEdgeAt(ViewTransform transform, Offset screenPosition) {
    for (final (bodyId, edgeIndex, start, end) in widget.referenceGhostEdges) {
      final startScreen = transform.sketchToScreen(start.$1, start.$2);
      final endScreen = transform.sketchToScreen(end.$1, end.$2);
      if (_distanceToSegmentScreen(screenPosition, startScreen, endScreen) <= _ghostHitRadiusPixels) {
        return (bodyId, edgeIndex);
      }
    }
    return null;
  }

  /// [_dispatchTap]'s drag-mode branch: drops whatever's grabbed if
  /// something is, otherwise tries to grab a Constraint label, Point, or
  /// Line at the cursor (checked in that order, same priority the old
  /// pointer-down-triggered label grab used). Returns whether the tap was
  /// consumed (grabbed or dropped something) - false falls through to
  /// ordinary select-tap handling (e.g. a tap on empty canvas, or on a
  /// Circle, which this gesture doesn't grab).
  bool _handleDragModeTap(SketchController controller, ViewTransform transform) {
    if (controller.isEntityGrabbed) {
      controller.dropGrabbedEntity();
      return true;
    }
    return _tryGrabAtCursor(controller, transform);
  }

  /// Picks up the Constraint label, Text resize handle, Point or Line at the cursor, if any (the grab half of
  /// [_handleDragModeTap], also what a mouse press-and-drag uses). True when something was picked up.
  bool _tryGrabAtCursor(SketchController controller, ViewTransform transform) {
    final cursorScreen = transform.sketchToScreen(controller.cursorX, controller.cursorY);
    final labelId = dimensionLabelAt(controller, transform, cursorScreen, _ghostHitRadiusPixels);
    if (labelId != null) {
      final center = dimensionLabelCenterScreen(controller, transform, labelId);
      final centerSketch = center == null ? null : transform.screenToSketch(center.dx, center.dy);
      final grabOffset = centerSketch == null ? null : (centerSketch.x - controller.cursorX, centerSketch.y - controller.cursorY);
      if (controller.beginLabelDrag(labelId, grabOffset: grabOffset)) return true;
    }
    final hitRadius = controller.hitRadiusForPixelsPerUnit(transform.pixelsPerUnit);
    // Checked before the general [dragGrabTargetAt] resolution below - a
    // Text's own resize handle sits outside its glyph fill, which is all
    // [dragGrabTargetAt]'s underlying hit-test ever checks (see
    // [SketchController.textResizeHandleGrabTargetAt]'s own doc comment).
    final resizeTextId = controller.textResizeHandleGrabTargetAt(controller.cursorX, controller.cursorY, hitRadius);
    if (resizeTextId != null) {
      return controller.beginTextResizeDrag(resizeTextId, controller.cursorX, controller.cursorY);
    }
    final target = controller.dragGrabTargetAt(controller.cursorX, controller.cursorY, hitRadius);
    if (controller.dragLogEnabled) {
      // ignore: avoid_print
      print('[SketchDrag] drag-mode tap at (${controller.cursorX.toStringAsFixed(3)}, ${controller.cursorY.toStringAsFixed(3)}) '
          'hitRadius=${hitRadius.toStringAsFixed(3)} -> ${target == null ? 'no target' : '${target.kind.name} ${target.id}'} '
          '(underConstrained=${controller.isUnderConstrained})');
    }
    if (target == null) return false;
    switch (target.kind) {
      case SelectionKind.point:
        return controller.beginPointDrag(target.id);
      case SelectionKind.line:
        return controller.beginLineDrag(target.id);
      default:
        return false;
    }
  }

  void _handlePointerDown(PointerDownEvent event, ViewTransform transform) {
    // Stage 23g: the marquee gesture only ever tracks one pointer - a
    // second finger touching down mid-drag is ignored outright rather than
    // feeding into the pinch/pan handling below, which would otherwise
    // fight the marquee over what the gesture even means.
    if (_marqueeActive) return;
    _noteDeviceKind(event.kind);
    final middleDoubleClick = _middleDoubleClick.registerPress(event);
    if (isMouseNavPress(event)) {
      if (middleDoubleClick) {
        zoomToFit();
        return;
      }
      _mouseNavAnchor = event.localPosition;
      _mouseNavIsSecondary = event.buttons == kSecondaryMouseButton;
      _mouseNavIsMiddle = event.buttons == kMiddleMouseButton;
      _mouseNavTravel = 0;
      return;
    }
    // Desktop input D2: how this press's select click applies (a mouse
    // click replaces, Ctrl+click toggles; touch keeps its own rule).
    widget.controller.selectClick = selectClickFor(event.kind);
    if (event.kind == PointerDeviceKind.mouse) {
      // Only the primary (left) button counts as a bare tap, same as a
      // touch tap - a right-click starts a pan drag instead (see
      // _handlePointerMove) and must not also dispatch a tap. A mouse's
      // cursor is always 1:1 with the pointer (see _handlePointerHover), so
      // syncing it to the down position here is a no-op in the normal case
      // and only matters if the button is pressed without a preceding
      // hover event.
      if (event.buttons & kPrimaryMouseButton != 0) {
        widget.controller.moveCursorAbsoluteScreen(event.localPosition, transform);
        // Desktop input D2: a mouse box select starts on drag, not after a
        // hold - see [_mouseMarqueeDownScreen]. Checked before the tap,
        // which may change what's under the press.
        final controller = widget.controller;
        _mouseClickDeferred = controller.isOnTextHandle(
          controller.cursorX,
          controller.cursorY,
          controller.hitRadiusForPixelsPerUnit(transform.pixelsPerUnit),
        );
        _mouseMarqueeDownScreen = !_mouseClickDeferred && _marqueeMayStartAt(event.localPosition, transform, byMouse: true)
            ? event.localPosition
            : null;
        if (!_mouseClickDeferred) _dispatchTap(transform);
        _mouseGrabDownScreen = widget.controller.mode == SketchMode.select && !widget.controller.isEntityGrabbed
            ? event.localPosition
            : null;
      }
      return;
    }
    // Touch-down never commits a point by itself - only a tap (a touch that
    // lifts again without much travel, see _handlePointerEnd) does that -
    // but is tracked here so a second finger touching down is seen by the
    // pinch/pan handling below, and so a single-finger touch ending without
    // much travel can be recognized as a tap.
    _activeTouches[event.pointer] = event.localPosition;
    if (_activeTouches.length != 1) {
      _multiTouchOccurred = true;
      return;
    }
    // Bug-fix round 2: a brand new single-finger touch (not a continuation
    // of one already in progress) is the one moment the cursor reappears
    // at canvas centre if a prior pan/zoom left it off-canvas - see
    // SketchController.resetCursorToCentreIfHidden's doc comment for why
    // this must never happen mid-drag instead.
    final size = _lastSize;
    if (size != null) {
      widget.controller.resetCursorToCentreIfHidden(size, transform);
    }
    _singleTouchTravel = 0;
    _multiTouchOccurred = false;
    _maybeStartLongPress(event.localPosition, transform);
  }

  void _handlePointerMove(PointerMoveEvent event, ViewTransform transform, Size size) {
    if (_marqueeActive) {
      setState(() => _marqueeCurrentScreen = event.localPosition);
      return;
    }
    final mouseMarqueeDown = _mouseMarqueeDownScreen;
    if (mouseMarqueeDown != null &&
        event.kind == PointerDeviceKind.mouse &&
        (event.localPosition - mouseMarqueeDown).distance > _tapTravelThreshold) {
      _mouseMarqueeDownScreen = null;
      _startMarquee(mouseMarqueeDown, byMouse: true);
      setState(() => _marqueeCurrentScreen = event.localPosition);
      return;
    }
    if (_longPressTimer != null) {
      final down = _longPressDownScreen;
      if (down != null && (event.localPosition - down).distance > _tapTravelThreshold) {
        _cancelLongPress();
      }
    }
    // Drag-mode's "swipe to move": a grab and its drop are two separate
    // taps (see _dispatchTap's drag-mode branch), so whatever's grabbed -
    // a Point, a Line, or now a Constraint label too - just rides along
    // with the ordinary cursor-move handling below for however many
    // separate swipe gestures happen in between, rather than needing its
    // own early-return/intercept branch the way the old continuous-hold
    // label drag did.
    if (event.kind == PointerDeviceKind.mouse) {
      final navAction = mouseNavActionForEvent(event);
      if (navAction != null) {
        _mouseNavTravel += event.delta.distance;
        // Panning never itself touches the cursor's sketch-space position
        // (see SketchController's class doc comment) - it may simply drift
        // off-canvas as a result, which is fine: the crosshair just stops
        // rendering (see _SketchPainter's isCursorVisible check) until the
        // next cursor-moving interaction brings it back.
        setState(() {
          _mouseNavAction = navAction;
          if (navAction == MouseNavAction.zoom) {
            _viewport.zoomAtScreenPoint(
              _mouseNavAnchor ?? event.localPosition,
              1 / dragZoomFactor(event.delta.dy),
              size,
              contentBoundingBox: widget.controller.geometryBoundingBox,
            );
          } else {
            _viewport.panByScreenDelta(event.delta);
          }
        });
      } else {
        final grabDown = _mouseGrabDownScreen;
        if (grabDown != null &&
            event.buttons & kPrimaryMouseButton != 0 &&
            (event.localPosition - grabDown).distance > _tapTravelThreshold) {
          _mouseGrabDownScreen = null;
          _mouseClickDeferred = false; // a drag, not a click
          if (widget.controller.mode == SketchMode.select && !widget.controller.isEntityGrabbed) {
            widget.controller.moveCursorAbsoluteScreen(grabDown, transform);
            if (_tryGrabAtCursor(widget.controller, transform)) {
              _mouseGrabActive = true;
              _mouseMarqueeDownScreen = null;
            }
          }
        }
        _refreshCursorMoveTimeIfMoved(event.localPosition);
        widget.controller.moveCursorAbsoluteScreen(event.localPosition, transform);
        _feedMouseSwipeToGrabbedEntity(event, transform);
      }
      return;
    }

    if (_activeTouches.length < 2) {
      // Single-finger: relative, scaled cursor movement, trackpad-style -
      // this is what determines where a subsequent tap commits (see
      // _dispatchTap, which always reads the cursor's current position,
      // never the tap's own screen location). Same relative+scaled delta
      // also drives a grabbed Point/Line/label, same as it always drove
      // the old continuous-hold Point drag - see
      // moveCursorRelative's touchSensitivity/zoom scaling. A label's
      // offset lives in screen space (unlike a Point/Line's absolute
      // cursor-position tracking), so it's fed this same raw touch delta
      // directly rather than through the cursor-position-based
      // [SketchController.updateGrabbedPosition].
      _singleTouchTravel += event.delta.distance;
      _refreshCursorMoveTimeIfMoved(event.localPosition);
      widget.controller.reportPixelsPerUnit(transform.pixelsPerUnit);
      widget.controller.moveCursorRelative(event.delta.dx, event.delta.dy, _viewport.zoom);
      if (widget.controller.isEntityGrabbed) {
        final labelId = widget.controller.draggingLabelId;
        if (labelId != null && !widget.controller.labelUsesPlacement(labelId)) {
          widget.controller.updateLabelDrag(event.delta, transform.pixelsPerUnit);
        } else {
          widget.controller.updateGrabbedPosition(widget.controller.cursorX, widget.controller.cursorY);
        }
      }
      return;
    }

    _multiTouchOccurred = true;
    final before = Map<int, Offset>.from(_activeTouches);
    _activeTouches[event.pointer] = event.localPosition;
    _applyPinchPan(before, _activeTouches, size);
  }

  /// Desktop input D4: a right click without a drag. The cursor goes where
  /// the click was; in select mode an entity under it is selected (unless
  /// already selected) and handed to [SketchCanvas.onContextMenuRequested],
  /// else the hit is null and the screen shows the empty-canvas menu.
  void _requestContextMenu(PointerEvent event, ViewTransform transform) {
    final callback = widget.onContextMenuRequested;
    if (callback == null) return;
    final controller = widget.controller;
    controller.moveCursorAbsoluteScreen(event.localPosition, transform);
    // W1b review: a right click on a dimension's label (a linked offset's too) selects that label and asks for the entity menu - where Delete
    // and, for a linked offset, Dissolve offset are. The entity hit-test below sees geometry only.
    if (controller.mode == SketchMode.select && widget.constraintLabelsVisible) {
      final labelId = dimensionLabelAt(controller, transform, event.localPosition, _ghostHitRadiusPixels);
      if (labelId != null && controller.selectLabelForContextMenu(labelId)) {
        callback(SketchSelection(kind: SelectionKind.constraint, id: labelId), event.position);
        return;
      }
    }
    final hit = controller.mode == SketchMode.select ? controller.selectUnderCursorForContextMenu(transform.pixelsPerUnit) : null;
    callback(hit, event.position);
  }

  void _handlePointerEnd(PointerEvent event, ViewTransform transform) {
    if (_marqueeActive) {
      _activeTouches.remove(event.pointer);
      setState(() => _endMarquee(transform));
      return;
    }
    // A pending (not yet fired) long-press timer never gets the chance to
    // fire if its pointer lifts first - same as any other gesture that's
    // still ambiguous when the pointer ends.
    _cancelLongPress();
    if (event.kind == PointerDeviceKind.mouse) {
      _mouseMarqueeDownScreen = null;
      _mouseGrabDownScreen = null;
      if (_mouseClickDeferred) {
        _mouseClickDeferred = false;
        if (event is PointerUpEvent) _dispatchTap(transform);
      }
      // Releasing the button drops what a mouse drag picked up.
      if (_mouseGrabActive) {
        _mouseGrabActive = false;
        if (widget.controller.isEntityGrabbed) widget.controller.dropGrabbedEntity();
      }
      _mouseNavAnchor = null;
      final isContextClick = event is PointerUpEvent && _mouseNavIsSecondary && _mouseNavTravel <= kTouchSlop;
      _mouseNavIsSecondary = false;
      final isMiddleClick = event is PointerUpEvent && _mouseNavIsMiddle && _mouseNavTravel <= kTouchSlop;
      _mouseNavIsMiddle = false;
      if (isMiddleClick && widget.controller.mode == SketchMode.draw) widget.controller.finishChain();
      if (_mouseNavAction != null) setState(() => _mouseNavAction = null);
      if (isContextClick) _requestContextMenu(event, transform);
      return;
    }

    // A lone finger lifting (not the tail end of a pinch) after barely
    // moving is a tap - the select/draw/dimension gesture - rather than a
    // drag. Deliberately the *only* path that can drop a grabbed Point/
    // Line/label now (via _dispatchTap's drag-mode branch, when this
    // counts as a tap) - a swipe that moved past the threshold just ends
    // this one touch/pinch-pan gesture without dropping anything, since
    // the entity is still grabbed and ready for another swipe or a final
    // drop-tap.
    final wasTap = event is PointerUpEvent &&
        _activeTouches.length == 1 &&
        !_multiTouchOccurred &&
        _singleTouchTravel < _tapTravelThreshold;
    _activeTouches.remove(event.pointer);
    if (wasTap) {
      _dispatchTap(transform);
    }
  }

  void _handlePointerSignal(PointerSignalEvent event, Size size) {
    if (event is PointerScrollEvent) {
      // Scrolling "down" (positive dy) zooms out, matching common map/CAD
      // tool conventions.
      // Desktop input D1: scaled by the scroll distance (one notch keeps the
      // old 10 %) - see [wheelZoomFactor]; inverted, since a bigger zoom
      // here means zoomed in.
      final scaleFactor = 1 / wheelZoomFactor(event.scrollDelta.dy, perNotch: 1 / 0.9, invert: ControlsPreferences.invertWheel);
      setState(() => _viewport.zoomAtScreenPoint(
            event.localPosition,
            scaleFactor,
            size,
            contentBoundingBox: widget.controller.geometryBoundingBox,
          ));
    }
  }

  /// Two-finger touch pan/zoom. Deliberately never touches the cursor's
  /// sketch-space position (same rationale as the mouse right-click pan in
  /// [_handlePointerMove]) - the cursor stays exactly where it was in the
  /// drawing throughout the gesture, simply disappearing from view if that
  /// point pans/zooms off-canvas, rather than snapping anywhere.
  void _applyPinchPan(Map<int, Offset> before, Map<int, Offset> after, Size size) {
    final beforeCentroid = _centroidOf(before.values);
    final afterCentroid = _centroidOf(after.values);
    final beforeSpread = _averageSpread(before.values, beforeCentroid);
    final afterSpread = _averageSpread(after.values, afterCentroid);
    final scaleFactor = beforeSpread > 1e-6 ? afterSpread / beforeSpread : 1.0;

    setState(() {
      _viewport.applyAnchoredZoomPan(
        anchorScreen: beforeCentroid,
        targetScreen: afterCentroid,
        scaleFactor: scaleFactor,
        size: size,
        contentBoundingBox: widget.controller.geometryBoundingBox,
      );
    });
  }

  Offset _centroidOf(Iterable<Offset> points) {
    var sum = Offset.zero;
    for (final point in points) {
      sum += point;
    }
    return sum / points.length.toDouble();
  }

  double _averageSpread(Iterable<Offset> points, Offset centroid) {
    if (points.length < 2) return 0;
    var total = 0.0;
    for (final point in points) {
      total += (point - centroid).distance;
    }
    return total / points.length;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        _lastSize = size;
        _notifyViewportChangedIfNeeded(size);
        final transform = _viewport.transformFor(size);
        return Stack(
          children: [
            AnimatedBuilder(
              animation: widget.controller,
              builder: (context, child) => MouseRegion(cursor: _canvasMouseCursor, child: child),
              child: Listener(
                onPointerDown: (e) => _handlePointerDown(e, transform),
                onPointerHover: (e) => _handlePointerHover(e, transform),
                onPointerMove: (e) => _handlePointerMove(e, transform, size),
                onPointerUp: (e) => _handlePointerEnd(e, transform),
                onPointerCancel: (e) => _handlePointerEnd(e, transform),
                onPointerSignal: (e) => _handlePointerSignal(e, size),
                child: AnimatedBuilder(
                  animation: widget.controller,
                  builder: (context, _) {
                    return CustomPaint(
                      size: size,
                      painter: _SketchPainter(
                        controller: widget.controller,
                        transform: transform,
                        referenceGhostSegments: widget.referenceGhostSegments,
                        referenceGhostVertices: widget.referenceGhostVertices,
                        referenceGhostEdges: widget.referenceGhostEdges,
                        referenceBodyHidden: widget.referenceBodyHidden,
                        labelsVisible: widget.constraintLabelsVisible,
                        canvasColor: widget.canvasColor,
                        canvasOpacity: widget.canvasOpacity,
                        hideCrosshair: _lastPointerKind == PointerDeviceKind.mouse,
                      ),
                    );
                  },
                ),
              ),
            ),
            AnimatedBuilder(
              animation: widget.controller,
              builder: (context, _) {
                final key = widget.controller.activeGhostKey;
                if (key == null) return const SizedBox.shrink();
                DimensionGhost? ghost;
                for (final candidate in widget.controller.ghosts) {
                  if (candidate.key == key) {
                    ghost = candidate;
                    break;
                  }
                }
                if (ghost == null) return const SizedBox.shrink();
                final anchor = _ghostLabelCenter(widget.controller, transform, ghost);
                if (anchor == null) return const SizedBox.shrink();
                return GhostValueEditor(
                  key: ValueKey(key),
                  controller: widget.controller,
                  ghost: ghost,
                  anchor: anchor,
                );
              },
            ),
            // Stage 23g: the live marquee rectangle - shrink-wraps to
            // whatever's been dragged so far between the long-press anchor
            // and the current pointer position, both screen-space.
            if (_marqueeActive)
              IgnorePointer(
                child: CustomPaint(
                  size: size,
                  painter: _MarqueePainter(
                    crossing: _marqueeCrossing,
                    rect: Rect.fromPoints(
                      _longPressDownScreen ?? Offset.zero,
                      _marqueeCurrentScreen ?? _longPressDownScreen ?? Offset.zero,
                    ),
                  ),
                ),
              ),
            // Stage 23g: the swell-and-pop circle that announces a
            // long-press just fired, right before the marquee itself
            // becomes draggable.
            AnimatedBuilder(
              animation: _longPressPopController,
              builder: (context, _) {
                final center = _longPressPopCenter;
                if (center == null) return const SizedBox.shrink();
                return IgnorePointer(
                  child: CustomPaint(
                    size: size,
                    painter: _LongPressPopPainter(
                      center: center,
                      radius: _longPressPopRadius.value,
                      opacity: _longPressPopOpacity.value,
                    ),
                  ),
                );
              },
            ),
            // Bug-fix: top:8 used to sit directly underneath (and get
            // obscured by) SketchScreen's own "Menu" FAB - a screen-level
            // Positioned(top: 8, left: 8) drawn on top of this whole canvas
            // (see sketch_screen.dart's 'sketch-menu-fab') - both anchored
            // to the exact same corner since SketchCanvas fills the full
            // screen. Dropped by the same ~64px one FAB's footprint plus a
            // gap that the drag-mode FAB already uses to clear
            // PlaneIndicator at the opposite corner (see that Positioned's
            // own bug-fix comment in sketch_screen.dart).
            Positioned(
              top: 72,
              left: 8,
              child: IconButton.filled(
                tooltip: withShortcut('Zoom to fit', CadShortcut.zoomToFit),
                icon: SvgPicture.asset(
                  'assets/icons/dimbar/dimbar_zoom_to_fit.svg',
                  width: 30,
                  height: 30,
                  colorFilter: ColorFilter.mode(
                    Theme.of(context).colorScheme.onPrimary,
                    BlendMode.srcIn,
                  ),
                ),
                onPressed: () => setState(
                  () => _viewport.zoomToFit(widget.controller.geometryBoundingBox, size),
                ),
              ),
            ),
            Positioned(
              bottom: 8,
              left: 8,
              child: AnimatedBuilder(
                animation: widget.controller,
                builder: (context, _) => PlaneIndicator(
                  plane: widget.controller.plane,
                  flip: widget.controller.flip,
                  rotationQuarterTurns: widget.controller.rotationQuarterTurns,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Stage 23g: the live marquee rectangle drawn while
/// [SketchCanvasState._marqueeActive] - a light fill plus a solid border,
/// matching the conventional "rubber-band select" look.
class _MarqueePainter extends CustomPainter {
  final Rect rect;

  /// Desktop input D2: a crossing box (mouse, right to left) is green.
  final bool crossing;

  const _MarqueePainter({required this.rect, this.crossing = false});

  @override
  void paint(Canvas canvas, Size size) {
    final colour = crossing ? kCrossingBoxColor : Colors.blue;
    canvas.drawRect(rect, Paint()..color = colour.withValues(alpha: 0.12));
    canvas.drawRect(
      rect,
      Paint()
        ..color = colour.withValues(alpha: 0.8)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(covariant _MarqueePainter oldDelegate) =>
      oldDelegate.rect != rect || oldDelegate.crossing != crossing;
}

/// Stage 23g: the swell-and-pop circle shown at the instant a long-press
/// fires - [radius] grows and [opacity] fades as
/// [SketchCanvasState._longPressPopController] runs.
class _LongPressPopPainter extends CustomPainter {
  final Offset center;
  final double radius;
  final double opacity;

  const _LongPressPopPainter({
    required this.center,
    required this.radius,
    required this.opacity,
  });

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = Colors.blue.withValues(alpha: opacity)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(covariant _LongPressPopPainter oldDelegate) =>
      oldDelegate.center != center || oldDelegate.radius != radius || oldDelegate.opacity != opacity;
}

/// Fixed screen-pixel radius of the angle ghost's arc, centered on the two
/// Lines' virtual intersection - independent of either Line's actual
/// length or the current zoom, same convention as the other dimension-line distances.
const double _angleGhostArcRadiusPixels = 40.0;

/// A Line's current midpoint in screen space - null if the Line or either
/// endpoint Point is missing. Shared by [_layoutGhost]'s line-anchored
/// ghost kinds and [_constraintLabelCenter]'s Angle case, mirroring
/// [_SketchPainter._lineMidpointScreen] for the free-function (non-painter)
/// call sites in this file.
Offset? _lineMidpointScreenFor(SketchController controller, ViewTransform transform, String? lineId) {
  final line = controller.lines[lineId];
  if (line == null) return null;
  final start = controller.points[line.startPointId];
  final end = controller.points[line.endPointId];
  if (start == null || end == null) return null;
  return (transform.sketchToScreen(start.x, start.y) + transform.sketchToScreen(end.x, end.y)) / 2;
}

/// A Line's two endpoints in screen space - [_lineMidpointScreenFor]'s
/// full-geometry sibling, needed by the angle ghost's arc layout below
/// (which needs each Line's actual direction, not just its midpoint).
(Offset, Offset)? _lineEndpointsScreenFor(
  SketchController controller,
  ViewTransform transform,
  String? lineId,
) {
  final line = controller.lines[lineId];
  if (line == null) return null;
  final start = controller.points[line.startPointId];
  final end = controller.points[line.endPointId];
  if (start == null || end == null) return null;
  return (transform.sketchToScreen(start.x, start.y), transform.sketchToScreen(end.x, end.y));
}

/// Where the infinite lines through (a1, a2) and (b1, b2) cross - null if
/// they're too close to parallel for that intersection to be numerically
/// meaningful (the angle ghost's own caller already only reaches this for
/// Lines confirmed non-parallel by [SketchController._linesAreParallel],
/// but a shallow angle can still place the intersection arbitrarily far
/// off-screen, which this also guards against by returning null past
/// [_maxAngleIntersectionDistance]).
Offset? _lineIntersectionScreen(Offset a1, Offset a2, Offset b1, Offset b2) {
  final denom = (a1.dx - a2.dx) * (b1.dy - b2.dy) - (a1.dy - a2.dy) * (b1.dx - b2.dx);
  if (denom.abs() < 1e-9) return null;
  final t = ((a1.dx - b1.dx) * (b1.dy - b2.dy) - (a1.dy - b1.dy) * (b1.dx - b2.dx)) / denom;
  final point = a1 + (a2 - a1) * t;
  if (!point.dx.isFinite || !point.dy.isFinite) return null;
  if ((point - a1).distance > _maxAngleIntersectionDistance) return null;
  return point;
}

/// See [_lineIntersectionScreen]'s own doc comment - screen pixels, well
/// past any plausible viewport size, so this only ever rejects a
/// genuinely degenerate (near-parallel-enough-to-blow-up) case.
const double _maxAngleIntersectionDistance = 20000.0;

/// The screen directions an angle dimension's arc runs between, from the shared rule (`angle_rays.dart` [angleRays], the same one the 3D
/// view and the label drag use): [valueDegrees] / [quadrant] pick which of the four angles at the vertex is drawn. Null for parallel or
/// missing lines.
(Offset, Offset)? _angleScreenDirections(
  SketchController controller,
  ViewTransform transform,
  String? line1Id,
  String? line2Id, {
  double? valueDegrees,
  int? quadrant,
}) {
  final line1 = controller.lines[line1Id];
  final line2 = controller.lines[line2Id];
  if (line1 == null || line2 == null) return null;
  final a1 = controller.points[line1.startPointId], a2 = controller.points[line1.endPointId];
  final b1 = controller.points[line2.startPointId], b2 = controller.points[line2.endPointId];
  if (a1 == null || a2 == null || b1 == null || b2 == null) return null;
  final rays = angleRays(
    line1Start: (a1.x, a1.y),
    line1End: (a2.x, a2.y),
    line2Start: (b1.x, b1.y),
    line2End: (b2.x, b2.y),
    valueDegrees: valueDegrees,
    quadrant: quadrant,
  );
  if (rays == null) return null;
  final v = transform.sketchToScreen(rays.vertex.$1, rays.vertex.$2);
  final d1 = transform.sketchToScreen(rays.vertex.$1 + rays.ray1.$1, rays.vertex.$2 + rays.ray1.$2) - v;
  final d2 = transform.sketchToScreen(rays.vertex.$1 + rays.ray2.$1, rays.vertex.$2 + rays.ray2.$2) - v;
  if (d1.distance < 1e-9 || d2.distance < 1e-9) return null;
  return (d1 / d1.distance, d2 / d2.distance);
}

/// Where an angle dimension's label goes on the flat canvas (bug report 2026-11-17 item 4): on the arc, in the direction of [restingCenter]
/// (the arc's middle until the label is dragged), not on the chord between the arc's ends. Dragged beyond an end of the arc, it sits where
/// it was dropped with a leader from that end.
({Offset labelCenter, Offset? leaderFrom}) _angleLabelOnArc(
  Offset vertex,
  Offset dir1,
  Offset dir2,
  Offset restingCenter,
  double radius,
) {
  final toLabel = restingCenter - vertex;
  final direction = toLabel.distance < 1e-9 ? dir1 : toLabel / toLabel.distance;
  double cross(Offset a, Offset b) => a.dx * b.dy - a.dy * b.dx;
  final turn = cross(dir1, dir2);
  final inside = turn.abs() < 1e-9 || (cross(dir1, direction) * turn >= 0 && cross(direction, dir2) * turn >= 0);
  final onCircle = vertex + direction * radius;
  if (inside) return (labelCenter: onCircle, leaderFrom: null);
  final end1 = vertex + dir1 * radius, end2 = vertex + dir2 * radius;
  final nearer = (onCircle - end1).distance <= (onCircle - end2).distance ? end1 : end2;
  return (labelCenter: onCircle, leaderFrom: nearer);
}

/// On-device feedback (bug fix): [_layoutGhost]'s own relative rejection for
/// the angle ghost's arc layout - how many multiples of the two Lines' own
/// midpoint-to-midpoint screen distance the virtual intersection is allowed
/// to sit at before falling back to the plain straight-line layout instead.
/// [_maxAngleIntersectionDistance] alone (an absolute constant) let a
/// technically-valid-but-far-off-screen intersection through, making the
/// whole arc invisible without ever triggering that guard - see the call
/// site's own doc comment for the full reasoning.
const double _maxAngleIntersectionRelativeDistance = 8.0;

/// On-device feedback: how close two [referenceGhostSegments] endpoints
/// (sketch-space units, not screen pixels) must land to count as the same
/// projected mesh vertex for [closedGhostLoops]'s own snap-merge - a
/// projection through floating point can leave what's conceptually the same
/// vertex a hair off between two edges that share it.
const double _ghostLoopSnapToleranceSquared = 1e-8; // (1e-4)^2

/// On-device feedback: recovers every simple closed loop [segments] (an
/// existing Body's real edges, projected onto this Sketch's plane - see
/// `SketchScreen.referenceGhostSegments`'s own doc comment) actually forms,
/// so [_SketchPainter._paintReferenceGhostFill] can shade them - "shade the
/// area enclosed by the lines projected onto the canvas" was the original
/// ask, never actually wired up for the projected ghost outline itself
/// (only the Sketch's own drawn profile was, via `closedProfileFills`).
/// Public (unlike this file's other geometry helpers) specifically so this
/// one - genuinely new graph logic, not a one-line tweak to something
/// already covered elsewhere - gets its own direct unit tests.
///
/// [segments] carries no id/topology of its own, just a flat, unordered bag
/// of (start, end) coordinate pairs (every visible Body's mesh edges merged
/// together) - unlike `SketchController.closedProfileFills`, which the
/// backend's own `detect_profile` already resolved into real outer/inner
/// loops from Points with real, comparable ids. Recovering loops from plain
/// float coordinates needs a short graph pass instead:
///  1. Snap-merge endpoints within [_ghostLoopSnapToleranceSquared] of each
///     other into shared node ids (an O(n) linear scan per point is fine at
///     the scale a Sketch's own visible Bodies produce - no spatial index
///     needed).
///  2. Only an edge between two nodes that *both* have degree exactly 2 in
///     the whole graph can be part of a simple closed loop - a node with
///     degree 1 is an open chain's own dangling end, degree 3+ is a
///     T-junction where some other, unrelated edge (an internal feature, a
///     different face's silhouette) meets this one. Filtering to
///     degree-2-only edges excludes both without needing to know *which*
///     edges belong to which loop up front - it falls out of the topology
///     itself.
///  3. Walk each remaining connected component from an arbitrary edge,
///     always taking the *other* edge at each node (a degree-2 node has
///     exactly one), until returning to the start - a real, traceable
///     simple cycle - or running out of node budget (a filtered-degree-2
///     open chain that never closes; discarded, not a loop).
///
/// v1 scope, deliberately not a full 2D boolean union: a loop with another
/// closed loop nested inside it (a face with a hole, silhouette-wise) fills
/// both independently rather than punching the inner one out - there's no
/// backend-computed inner/outer ordering to lean on the way
/// `closedProfileFills`'s own `ProfileLoopDto.innerLoops` gives it.
List<List<(double, double)>> closedGhostLoops(List<((double, double), (double, double))> segments) {
  final nodePositions = <(double, double)>[];
  int nodeIdFor((double, double) point) {
    for (var i = 0; i < nodePositions.length; i++) {
      final dx = nodePositions[i].$1 - point.$1;
      final dy = nodePositions[i].$2 - point.$2;
      if (dx * dx + dy * dy <= _ghostLoopSnapToleranceSquared) return i;
    }
    nodePositions.add(point);
    return nodePositions.length - 1;
  }

  final edges = <(int, int)>[];
  for (final segment in segments) {
    final a = nodeIdFor(segment.$1);
    final b = nodeIdFor(segment.$2);
    if (a != b) edges.add((a, b)); // excludes a zero-length segment after snapping
  }

  final degree = <int, int>{};
  for (final (a, b) in edges) {
    degree[a] = (degree[a] ?? 0) + 1;
    degree[b] = (degree[b] ?? 0) + 1;
  }

  final loopEdges = [
    for (final edge in edges)
      if (degree[edge.$1] == 2 && degree[edge.$2] == 2) edge,
  ];

  final adjacency = <int, List<(int, int)>>{}; // node -> [(neighborNode, edgeIndex into loopEdges)]
  for (var i = 0; i < loopEdges.length; i++) {
    final (a, b) = loopEdges[i];
    (adjacency[a] ??= []).add((b, i));
    (adjacency[b] ??= []).add((a, i));
  }

  final visitedEdges = <int>{};
  final loops = <List<(double, double)>>[];
  for (var startEdgeIndex = 0; startEdgeIndex < loopEdges.length; startEdgeIndex++) {
    if (visitedEdges.contains(startEdgeIndex)) continue;
    final startNode = loopEdges[startEdgeIndex].$1;
    final loopNodeIds = <int>[startNode];
    var currentNode = startNode;
    var currentEdgeIndex = startEdgeIndex;
    var closed = false;
    for (var step = 0; step <= loopEdges.length; step++) {
      visitedEdges.add(currentEdgeIndex);
      final neighbors = adjacency[currentNode]!;
      final other = neighbors.firstWhere(
        (n) => n.$2 != currentEdgeIndex,
        orElse: () => neighbors.first,
      );
      if (other.$1 == startNode) {
        closed = true;
        break;
      }
      loopNodeIds.add(other.$1);
      currentNode = other.$1;
      currentEdgeIndex = other.$2;
    }
    if (closed && loopNodeIds.length >= 3) {
      loops.add([for (final id in loopNodeIds) nodePositions[id]]);
    }
  }
  return loops;
}

/// The midpoint between two Lines' own midpoints - the "between the two
/// entities" anchor heuristic (Stage 23e) shared by every value-less
/// two-Line constraint type (Parallel/Perpendicular/EqualLength/Collinear).
Offset? _twoLineMidpointScreen(
  SketchController controller,
  ViewTransform transform,
  String line1Id,
  String line2Id,
) {
  final mid1 = _lineMidpointScreenFor(controller, transform, line1Id);
  final mid2 = _lineMidpointScreenFor(controller, transform, line2Id);
  if (mid1 == null || mid2 == null) return null;
  return (mid1 + mid2) / 2;
}

/// Where the dimension being placed ([ghost]) draws its label on the flat canvas, in screen pixels - the point the value editor anchors
/// to and a click on the label is tested against. Null when its geometry is missing.
Offset? _ghostLabelCenter(SketchController controller, ViewTransform transform, DimensionGhost ghost) {
  final constraint = controller.ghostAsConstraint(ghost);
  if (constraint == null) return null;
  final offset = _placedLabelPixelOffset(controller, transform, constraint, controller.ghostPlacement(ghost));
  if (constraint is DistanceConstraintDto && controller.isRadiusDistanceConstraint(constraint)) {
    return _radialDimensionGeometry(controller, transform, constraint, offset)?.labelCenter;
  }
  return _constraintLabelCenter(controller, transform, constraint, offset);
}

/// How close (screen pixels) a tap must land to a ghost's label center to
/// count as tapping that ghost - generous, in the same spirit as Stage 13
/// item 3's 44px touch target, since a ghost's rendered pill is small.
const double _ghostHitRadiusPixels = 20.0;

/// Screen-space point-to-segment distance - shared by
/// [SketchCanvasState._referenceGhostEdgeAt] (the only caller that needs
/// segment, rather than point, hit-testing against ghost data). Clamped to
/// the segment's own extent (not the infinite line through it), same
/// convention as [SketchController]'s own sketch-space `_distanceToSegment`
/// - that one lives in a different file/library and operates in sketch
/// units, so this is its screen-pixel counterpart rather than a shared
/// import.
double _distanceToSegmentScreen(Offset point, Offset start, Offset end) {
  final segment = end - start;
  final lengthSquared = segment.dx * segment.dx + segment.dy * segment.dy;
  if (lengthSquared < 1e-9) return (point - start).distance;
  var t = ((point - start).dx * segment.dx + (point - start).dy * segment.dy) / lengthSquared;
  t = t.clamp(0.0, 1.0);
  final closest = start + segment * t;
  return (point - closest).distance;
}

/// The key of whichever currently-rendered ghost's label [screenPosition]
/// landed on, or null if it missed all of them - see
/// [SketchCanvasState._dispatchTap].
String? _ghostKeyAt(SketchController controller, ViewTransform transform, Offset screenPosition) {
  for (final ghost in controller.ghosts) {
    final center = _ghostLabelCenter(controller, transform, ghost);
    if (center == null) continue;
    if ((screenPosition - center).distance <= _ghostHitRadiusPixels) {
      return ghost.key;
    }
  }
  return null;
}

/// On-device feedback: default distance (screen pixels) a radius/diameter
/// dimension's label rests past the circle/arc's rim, along the entity's
/// own default direction, the very first time it's drawn (before the user
/// has ever dragged its label) - purely an initial resting offset, *not* a
/// minimum/maximum on where the label can subsequently be placed (an
/// earlier version of [_radialDimensionGeometry] also used this to clamp
/// the label's final on-screen distance from the rim, which is exactly
/// what made it impossible to drag a label to live anywhere the user
/// wanted, including inside the circle's own boundary - see that
/// function's own doc comment).
const double _radialLegLength = 24.0;

/// Screen-space geometry for a radius/diameter dimension's leader - see
/// [_radialDimensionGeometry]. [touchScreen] is where the leader's arrow
/// touches the circle/arc boundary; [touchCanvasAngle] is that touch
/// point's angle (Flutter canvas convention: 0 = +X, positive = clockwise)
/// around [centerScreen], used by [_SketchPainter] to test it against an
/// Arc's own drawn sweep. [shoulderScreen] and [labelCenter] are always
/// the same point (kept as two fields so [_SketchPainter]'s existing
/// two-segment draw calls stay harmless no-ops on the second segment) -
/// [touchCanvasAngle] is derived from [labelCenter]'s own bearing from
/// [centerScreen], so the straight line from [touchScreen] to
/// [labelCenter] is always already radially aligned; no separate kink is
/// needed to keep it touching the boundary at the right angle.
/// [oppositeTouchScreen] is the diametrically-opposite touch point (on the
/// far side of the centre) - always computed (cheap), but only drawn for a
/// diameter dimension.
class RadialDimensionGeometry {
  final Offset centerScreen;
  final double radiusPixels;
  final double touchCanvasAngle;
  final Offset touchScreen;
  final Offset shoulderScreen;
  final Offset labelCenter;
  final Offset oppositeTouchScreen;

  const RadialDimensionGeometry({
    required this.centerScreen,
    required this.radiusPixels,
    required this.touchCanvasAngle,
    required this.touchScreen,
    required this.shoulderScreen,
    required this.labelCenter,
    required this.oppositeTouchScreen,
  });
}

/// Technical-drawing-norms pass: a radius/diameter leader used to always
/// point at the constraint's own (arbitrary, fixed-at-creation) rim/start/
/// end Point regardless of where its label had been dragged - a better UX
/// makes the leader actually point wherever the label currently sits,
/// sweeping continuously around the centre as the label is dragged, with
/// the arrowhead always landing exactly on the circle/arc's boundary at
/// that angle (never on a fixed, possibly poorly-placed Point). [c]'s own
/// [DistanceConstraintDto.pointBId] is used only to derive the *default*
/// angle (where the leader points before it's ever been dragged) - once
/// [labelOffset] is non-zero, the touch point is recomputed purely from
/// [c]'s centre Point, its solved radius ([DistanceConstraintDto.distance]),
/// and the angle implied by the dragged label position. Returns null if
/// either endpoint Point is missing or the radius is degenerate.
///
/// Bug-fix round: [labelCenter] is now exactly [labelOffset] applied to the
/// default resting position - the *entire* drag is honoured, not just its
/// horizontal component. An earlier version clamped the label's final
/// distance from centre back onto a fixed [_radialLegLength] "shoulder"
/// (only the horizontal drag component ever reached the screen; vertical
/// drag only ever fed into the touch angle, never the label's own resting
/// distance), which made it impossible to park the label anywhere close to,
/// or inside, the circle's own boundary - exactly the restriction reported
/// as "the length of the arrow before the leg is the limiting factor".
/// Since [touchCanvasAngle] is derived from this same [labelCenter]'s
/// bearing from [centerScreen], [touchScreen] and [labelCenter] always sit
/// on one straight radial line by construction - already "the arrow aligned
/// to the leader line" technical-drawing norms call for - so no separate
/// kink is needed to reach it.
RadialDimensionGeometry? _radialDimensionGeometry(
  SketchController controller,
  ViewTransform transform,
  DistanceConstraintDto c,
  Offset labelOffset,
) {
  final center = controller.points[c.pointAId];
  final rim = controller.points[c.pointBId];
  if (center == null || rim == null) return null;
  final centerScreen = transform.sketchToScreen(center.x, center.y);
  final radiusPixels = c.distance * transform.pixelsPerUnit;
  if (radiusPixels < 1e-6) return null;

  final rimScreen = transform.sketchToScreen(rim.x, rim.y);
  final defaultDelta = rimScreen - centerScreen;
  final defaultLength = defaultDelta.distance;
  final defaultDirection = defaultLength < 1e-6 ? const Offset(1, 0) : defaultDelta / defaultLength;

  final labelCenter = centerScreen + defaultDirection * (radiusPixels + _radialLegLength) + labelOffset;
  final desiredDelta = labelCenter - centerScreen;
  final touchCanvasAngle = desiredDelta.distance < 1e-6
      ? math.atan2(defaultDirection.dy, defaultDirection.dx)
      : math.atan2(desiredDelta.dy, desiredDelta.dx);
  final direction = Offset(math.cos(touchCanvasAngle), math.sin(touchCanvasAngle));
  final touchScreen = centerScreen + direction * radiusPixels;
  // Always the same point as labelCenter (see this function's own doc
  // comment) - kept as a separate field only so [_SketchPainter]'s
  // touch->shoulder->label two-segment draw stays valid (the second
  // segment is simply a harmless zero-length no-op).
  final shoulderScreen = labelCenter;

  return RadialDimensionGeometry(
    centerScreen: centerScreen,
    radiusPixels: radiusPixels,
    touchCanvasAngle: touchCanvasAngle,
    touchScreen: touchScreen,
    shoulderScreen: shoulderScreen,
    labelCenter: labelCenter,
    oppositeTouchScreen: centerScreen * 2 - touchScreen,
  );
}

/// Bug fix (on-device feedback: "when I drop a point on the origin/another
/// point a coincident constraint is created... the problem is I can't see
/// the constraint label - as it's a grounding constraint the user may want
/// to delete it, so it should be visible"): a Coincident constraint's own
/// two Points sit at the exact same location by definition, so a bare
/// pair-glyph's own midpoint is that same point - the badge used to render
/// directly on top of the Point marker itself, indistinguishable/
/// unclickable. A small fixed screen-pixel default nudge only kicks in
/// when the two projected Points are (near-)coincident, so every other
/// pair-glyph (V/H, Parallel, Perpendicular, ... which always separate two
/// genuinely distinct entities) is unaffected. Shared by
/// [_SketchPainter._paintAxisIndicator]/[_paintTwoLineGlyph]-equivalent
/// callers and [_constraintLabelCenter] so they can never drift apart -
/// same fix, same constant, as the embedded 3D viewport's own
/// `sketch_constraint_overlay.dart`.
const Offset _coincidentGlyphNudge = Offset(14, -14);

Offset _pairGlyphMidpoint(Offset a, Offset b) {
  final midpoint = (a + b) / 2;
  return (a - b).distance < 1e-6 ? midpoint + _coincidentGlyphNudge : midpoint;
}

/// A Point pair's screen-space midpoint - null if either Point is missing.
/// Shared by [_constraintLabelCenter]'s Vertical/Horizontal/Coincident
/// cases, mirroring [_SketchPainter._paintAxisIndicator]'s own midpoint
/// layout.
Offset? _pointPairMidpointScreen(
  SketchController controller,
  ViewTransform transform,
  String pointAId,
  String pointBId,
) {
  final a = controller.points[pointAId];
  final b = controller.points[pointBId];
  if (a == null || b == null) return null;
  return _pairGlyphMidpoint(transform.sketchToScreen(a.x, a.y), transform.sketchToScreen(b.x, b.y));
}

/// The perpendicular offset distance for a linear/line-distance dimension's
/// own dimension line - shared by [_SketchPainter._paintDistanceDimension]/
/// [_SketchPainter._paintLineDistanceDimension] and their
/// [_constraintLabelCenter] twins below, all four of which call this exact
/// function so painting and hit-testing can never disagree about where the
/// line itself sits (previously two *separate* formulas - see git history -
/// which is what let a dragged dimension's regrab hit-box drift away from
/// its actually-rendered position). [normal] must be a unit vector in this
/// dimension's own canonical offset direction - the vertical/horizontal
/// cases use their own fixed axis-aligned normal (no sign ambiguity to
/// canonicalize); the diagonal/generic case uses [_canonicalPerpendicular]
/// instead of a raw per-point-order cross product. The magnitude is floored
/// so the dimension line can't collapse onto the geometry it measures; the
/// sign is free to flip, so dragging the label to the other side of the
/// measured entities moves the whole dimension there too, same as a real
/// CAD tool allows.
const double _defaultDimensionOffset = 18.0;
const double _minDimensionOffsetMagnitude = 6.0;

double _dimensionOffsetDistance(Offset normal, Offset labelOffset) {
  if (labelOffset == Offset.zero) return _defaultDimensionOffset;
  final projected = labelOffset.dx * normal.dx + labelOffset.dy * normal.dy;
  final raw = _defaultDimensionOffset + projected;
  if (raw.abs() < _minDimensionOffsetMagnitude) {
    return raw.isNegative ? -_minDimensionOffsetMagnitude : _minDimensionOffsetMagnitude;
  }
  return raw;
}

/// A unit vector perpendicular to [delta], canonicalized to a fixed
/// screen-relative sign regardless of [delta]'s own direction - so the same
/// physical dimension line always offsets the same way whichever of its two
/// Points happens to be stored as A vs B (swapping them negates [delta],
/// which would otherwise negate this too).
///
/// On-device feedback ("swiping up/down moves the dimension in the wrong
/// direction"): this arbitrary point-storage-order dependency, not the drag
/// math itself, was the actual root cause for a diagonal (non-axis-aligned)
/// dimension - roughly half of them (whichever happened to have their two
/// Points created "backwards" relative to their sibling dimensions)
/// offset from an identical drag gesture in the visually opposite direction
/// from the rest. Vertical/Horizontal dimensions were never affected (they
/// already use a fixed `Offset(1,0)`/`Offset(0,1)` normal, not one derived
/// from point order).
Offset _canonicalPerpendicular(Offset delta) {
  final length = delta.distance;
  if (length < 1e-6) return const Offset(0, -1);
  var normal = Offset(-delta.dy, delta.dx) / length;
  // Prefer pointing up-screen (negative dy); for a perfectly horizontal
  // line (dy ~ 0) prefer +x instead - an arbitrary but *fixed* convention,
  // chosen once here rather than inherited from whichever Point a given
  // dimension happened to store as "A".
  if (normal.dy > 1e-9 || (normal.dy.abs() <= 1e-9 && normal.dx < 0)) {
    normal = -normal;
  }
  return normal;
}

/// On-device feedback ("dimensions should be movable anywhere, leaders and
/// extension lines should work as expected"): once a linear/line-distance
/// dimension's own dimension line has been positioned ([p1]/[p2] - already
/// offset perpendicular to the measured geometry via
/// [_dimensionOffsetDistance]), this places the label itself - honoring
/// whatever's left of [labelOffset] *along* that line (its perpendicular
/// component was already spent moving the line above), with a short leader
/// back to the line once the label has actually moved off it, mirroring
/// [_radialDimensionGeometry]'s own shoulder-and-landing-leg pattern
/// (a radius/diameter dimension's label has always been freely
/// repositionable this way - this brings linear/line-distance dimensions to
/// parity with it instead of inventing a new pattern).
///
/// Below [_dimensionLeaderThreshold] the label just sits on the line's own
/// midpoint with no leader - a previous on-device round explicitly rejected
/// a leader appearing for a *plain perpendicular* drag (see
/// [_dimensionOffsetDistance]'s call sites' own git history: "not how a
/// real technical drawing looks, reported as an unwanted extra line"), and
/// this preserves that outcome for exactly that case; a leader now only
/// appears once the label is deliberately slid *along* the line, which is
/// new freedom this fix adds, not the old complaint reappearing.
const double _dimensionLeaderThreshold = 4.0;

/// [tangent] lets a caller whose dimension line runs along a fixed,
/// orientation-defined axis (vertical/horizontal - see
/// [_constraintLabelCenter]/[_SketchPainter._paintDistanceDimension]'s own
/// `vertical`/`horizontal` cases) pass that axis in directly instead of
/// deriving it from `p2 - p1`, mirroring why those same call sites already
/// use a fixed [_canonicalPerpendicular]-style normal rather than one
/// derived from `aScreen`/`bScreen`'s own arbitrary point-storage order
/// (`p1`/`p2` there are built from whichever Point the backend happens to
/// store as A vs B, not a stable "start"/"end" the way a Line's own
/// endpoints are) - so the sign of the *along*-the-line drag direction
/// itself can never depend on that order either, kept explicit and
/// order-independent the same way the perpendicular offset already is,
/// rather than left implicit in `p2 - p1`. Left null (derived from `p2 -
/// p1` as before) for the generic/diagonal case, which has no fixed axis to
/// pass.
({Offset labelCenter, Offset? leaderFrom}) _dimensionLabelPlacement(
  Offset p1,
  Offset p2,
  Offset labelOffset, {
  Offset? tangent,
}) {
  final anchor = (p1 + p2) / 2;
  final Offset resolvedTangent;
  if (tangent != null) {
    resolvedTangent = tangent;
  } else {
    final delta = p2 - p1;
    final length = delta.distance;
    if (length < 1e-6) return (labelCenter: anchor, leaderFrom: null);
    resolvedTangent = delta / length;
  }
  final along = labelOffset.dx * resolvedTangent.dx + labelOffset.dy * resolvedTangent.dy;
  if (along.abs() < _dimensionLeaderThreshold) return (labelCenter: anchor, leaderFrom: null);
  return (labelCenter: anchor + resolvedTangent * along, leaderFrom: anchor);
}

/// [controller]'s Point positions, for `dimension_types.dart`.
PointAt _pointAtFor(SketchController controller) => (id) {
      final point = controller.points[id];
      return point == null ? null : (point.x, point.y);
    };

/// A part D dimension (bug report 2026-11-18) laid out with its label moved [labelOffset] pixels from its default place - the same
/// pixel-offset convention the older painters use (see [dimensionLabelPixelOffset]), turned back into a placement so the layout is the
/// one the 3D view draws.
DimensionLayout? _laidOutDimensionForOffset(
  SketchController controller,
  ViewTransform transform,
  ConstraintDto constraint,
  Offset labelOffset,
) {
  final at = _pointAtFor(controller);
  final standard = dimensionLayout(constraint, at, null);
  if (standard == null) return null;
  if (labelOffset == Offset.zero) return standard;
  final screen = transform.sketchToScreen(standard.label.$1, standard.label.$2) + labelOffset;
  final sketch = transform.screenToSketch(screen.dx, screen.dy);
  final placement = dimensionPlacementAt(constraint, at, (sketch.x, sketch.y));
  return placement == null ? standard : dimensionLayout(constraint, at, placement);
}

/// [constraint]'s actual on-screen label center (with [labelOffset] already
/// applied), for hit-testing a [SketchMode.select] tap against it (new work
/// package item 4) - mirrors each of [_SketchPainter._paintDimensionOverlays]'s
/// per-type layouts exactly, so a tap is recognized precisely where the
/// label is actually drawn.
Offset? _constraintLabelCenter(
  SketchController controller,
  ViewTransform transform,
  ConstraintDto constraint,
  Offset labelOffset,
) {
  if (isLaidOutDimension(constraint)) {
    final layout = _laidOutDimensionForOffset(controller, transform, constraint, labelOffset);
    return layout == null ? null : transform.sketchToScreen(layout.label.$1, layout.label.$2);
  }
  switch (constraint) {
    case DistanceConstraintDto c:
      // Cardinal-point axis constraints (see SketchController.
      // isCardinalAxisConstraint's own doc comment) are pure solver plumbing
      // - never rendered, so never hit-testable either.
      if (controller.isCardinalAxisConstraint(c)) return null;
      if (controller.isRadiusDistanceConstraint(c)) {
        // _radialDimensionGeometry already bakes labelOffset into its own
        // anchor math (it drives the leader's angle, not just a post-hoc
        // translation) - see its own doc comment - so it's returned as-is,
        // unlike every other case below.
        return _radialDimensionGeometry(controller, transform, c, labelOffset)?.labelCenter;
      }
      // Technical-drawing-norms pass: an Ellipse axis constraint (still
      // centre-to-tip under the hood) renders/hit-tests as an ordinary
      // tip-to-tip length dimension instead - see
      // [SketchController.ellipseAxisForDistanceConstraint]'s own doc
      // comment.
      final ellipseAxis = controller.ellipseAxisForDistanceConstraint(c);
      final String pointAId;
      final String pointBId;
      if (ellipseAxis != null) {
        (pointAId, pointBId) = ellipseAxis;
      } else {
        pointAId = c.pointAId;
        pointBId = c.pointBId;
      }
      final a = controller.points[pointAId];
      final b = controller.points[pointBId];
      if (a == null || b == null) return null;
      final aScreen = transform.sketchToScreen(a.x, a.y);
      final bScreen = transform.sketchToScreen(b.x, b.y);
      // Calls the exact same [_dimensionOffsetDistance]/
      // [_canonicalPerpendicular]/[_dimensionLabelPlacement] helpers
      // [_SketchPainter._paintDistanceDimension] does, so this can never
      // drift from where the dimension is actually drawn (see those
      // helpers' own doc comments for the on-device bugs that divergence
      // caused).
      final Offset p1;
      final Offset p2;
      Offset? tangent;
      switch (c.orientation) {
        case 'vertical':
          const normal = Offset(1, 0);
          final offsetX = math.max(aScreen.dx, bScreen.dx) + _dimensionOffsetDistance(normal, labelOffset);
          p1 = Offset(offsetX, aScreen.dy);
          p2 = Offset(offsetX, bScreen.dy);
          // Bug fix (on-device feedback: "on a vertical dimension, up/down
          // swiping is reversed"): a fixed down-screen tangent, independent
          // of whether `a`/`b` (arbitrary tap order for a point-to-point
          // dimension, unlike a Line's own fixed start/end) put the higher
          // or lower Point first - see [_dimensionLabelPlacement]'s own
          // `tangent` doc comment.
          tangent = const Offset(0, 1);
        case 'horizontal':
          const normal = Offset(0, 1);
          final offsetY = math.max(aScreen.dy, bScreen.dy) + _dimensionOffsetDistance(normal, labelOffset);
          p1 = Offset(aScreen.dx, offsetY);
          p2 = Offset(bScreen.dx, offsetY);
          // Same fix as `vertical` above, for left/right instead of up/down.
          tangent = const Offset(1, 0);
        default:
          final delta = bScreen - aScreen;
          if (delta.distance < 1e-6) return null;
          final normal = _canonicalPerpendicular(delta);
          final offsetVec = normal * _dimensionOffsetDistance(normal, labelOffset);
          p1 = aScreen + offsetVec;
          p2 = bScreen + offsetVec;
      }
      return _dimensionLabelPlacement(p1, p2, labelOffset, tangent: tangent).labelCenter;
    case VerticalConstraintDto c:
      final base = _pointPairMidpointScreen(controller, transform, c.pointAId, c.pointBId);
      return base == null ? null : base + labelOffset;
    case HorizontalConstraintDto c:
      final base = _pointPairMidpointScreen(controller, transform, c.pointAId, c.pointBId);
      return base == null ? null : base + labelOffset;
    case AngleConstraintDto c:
      // Mirrors _paintDimensionOverlays' own hide rule - never rendered, so
      // never hit-testable either. See
      // SketchController.isImplicitPolygonEdgeTie's own doc comment.
      if (controller.isImplicitPolygonEdgeTie(c.line1Id, c.line2Id)) return null;
      // Calls the exact same intersection/arc-radius math
      // [_SketchPainter._paintAngleDimension] does, so this can never drift
      // from where the dimension is actually drawn.
      final midA = _lineMidpointScreenFor(controller, transform, c.line1Id);
      final midB = _lineMidpointScreenFor(controller, transform, c.line2Id);
      if (midA == null || midB == null) return null;
      final endpointsA = _lineEndpointsScreenFor(controller, transform, c.line1Id);
      final endpointsB = _lineEndpointsScreenFor(controller, transform, c.line2Id);
      final intersection = endpointsA != null && endpointsB != null
          ? _lineIntersectionScreen(endpointsA.$1, endpointsA.$2, endpointsB.$1, endpointsB.$2)
          : null;
      final refDistance = (midB - midA).distance;
      final intersectionTooFar = intersection != null &&
          refDistance > 1e-6 &&
          ((intersection - midA).distance > refDistance * _maxAngleIntersectionRelativeDistance ||
              (intersection - midB).distance > refDistance * _maxAngleIntersectionRelativeDistance);
      if (intersection == null || intersectionTooFar) {
        return (midA + midB) / 2 + labelOffset;
      }
      final directions = _angleScreenDirections(
        controller,
        transform,
        c.line1Id,
        c.line2Id,
        valueDegrees: c.angleDegrees,
        quadrant: c.quadrant,
      );
      if (directions == null) {
        return (midA + midB) / 2 + labelOffset;
      }
      final (dir1, dir2) = directions;
      final bisector = dir1 + dir2;
      final bisectorDirection = bisector.distance < 1e-6 ? Offset(-dir1.dy, dir1.dx) : bisector / bisector.distance;
      final restingCenter = intersection + bisectorDirection * _angleGhostArcRadiusPixels + labelOffset;
      final radius = math.max((restingCenter - intersection).distance, _minDimensionOffsetMagnitude);
      return _angleLabelOnArc(intersection, dir1, dir2, restingCenter, radius).labelCenter;
    case LineDistanceConstraintDto c:
      // Calls the exact same [_dimensionOffsetDistance]/
      // [_dimensionLabelPlacement] helpers
      // [_SketchPainter._paintLineDistanceDimension] does (see
      // [_dimensionOffsetDistance]'s own doc comment) - must still mirror
      // that method's own perpendicular-foot layout to derive p1/p2 in the
      // first place, since a Line-to-Line distance has no single pair of
      // constrained Points the way DistanceConstraintDto does.
      final midA = _lineMidpointScreenFor(controller, transform, c.line1Id);
      final endpointsA = _lineEndpointsScreenFor(controller, transform, c.line1Id);
      final endpointsB = _lineEndpointsScreenFor(controller, transform, c.line2Id);
      if (midA == null || endpointsA == null || endpointsB == null) return null;
      final dirA = endpointsA.$2 - endpointsA.$1;
      final lengthA = dirA.distance;
      if (lengthA < 1e-6) return null;
      final alongA = dirA / lengthA;
      final perpToA = Offset(-dirA.dy, dirA.dx) / lengthA;
      final toLineB = endpointsB.$1 - midA;
      final t = toLineB.dx * perpToA.dx + toLineB.dy * perpToA.dy;
      final midB = midA + perpToA * t;
      final offset = alongA * _dimensionOffsetDistance(alongA, labelOffset);
      final p1 = midA + offset;
      final p2 = midB + offset;
      return _dimensionLabelPlacement(p1, p2, labelOffset).labelCenter;
    // Stage 23e: extends label rendering/hit-testing to every remaining
    // constraint type. AtMidpointConstraintDto is deliberately excluded -
    // Stage 22 decided it renders no badge at all, since it's purely a
    // construction-time fixup with nothing useful to label or delete from
    // the canvas.
    case CoincidentConstraintDto c:
      final base = _pointPairMidpointScreen(controller, transform, c.pointAId, c.pointBId);
      return base == null ? null : base + labelOffset;
    case ParallelConstraintDto c:
      final base = _twoLineMidpointScreen(controller, transform, c.line1Id, c.line2Id);
      return base == null ? null : base + labelOffset;
    case PerpendicularConstraintDto c:
      if (controller.isImplicitEllipseAxisPerpendicular(c.line1Id, c.line2Id)) return null;
      final base = _twoLineMidpointScreen(controller, transform, c.line1Id, c.line2Id);
      return base == null ? null : base + labelOffset;
    case EqualLengthConstraintDto c:
      if (controller.isImplicitPolygonEdgeTie(c.line1Id, c.line2Id)) return null;
      final base = _twoLineMidpointScreen(controller, transform, c.line1Id, c.line2Id);
      return base == null ? null : base + labelOffset;
    case CollinearConstraintDto c:
      final base = _twoLineMidpointScreen(controller, transform, c.line1Id, c.line2Id);
      return base == null ? null : base + labelOffset;
    case PointLineDistanceConstraintDto c:
      // Calls the exact same perpendicular-foot/extension-line layout
      // [_SketchPainter._paintPointLineDistanceDimension] does.
      final point = controller.points[c.pointId];
      final line = controller.lines[c.lineId];
      if (point == null || line == null) return null;
      final lineStart = controller.points[line.startPointId];
      final lineEnd = controller.points[line.endPointId];
      if (lineStart == null || lineEnd == null) return null;
      final pointScreen = transform.sketchToScreen(point.x, point.y);
      final lineStartScreen = transform.sketchToScreen(lineStart.x, lineStart.y);
      final lineEndScreen = transform.sketchToScreen(lineEnd.x, lineEnd.y);
      final lineDx = lineEndScreen.dx - lineStartScreen.dx;
      final lineDy = lineEndScreen.dy - lineStartScreen.dy;
      final lineLenSq = lineDx * lineDx + lineDy * lineDy;
      final Offset footScreen;
      if (lineLenSq < 1e-9) {
        footScreen = lineStartScreen;
      } else {
        final t = ((pointScreen.dx - lineStartScreen.dx) * lineDx + (pointScreen.dy - lineStartScreen.dy) * lineDy) /
            lineLenSq;
        footScreen = Offset(lineStartScreen.dx + t * lineDx, lineStartScreen.dy + t * lineDy);
      }
      final delta = footScreen - pointScreen;
      if (delta.distance < 1e-6) return pointScreen + labelOffset;
      final normal = _canonicalPerpendicular(delta);
      final offsetVec = normal * _dimensionOffsetDistance(normal, labelOffset);
      final p1 = pointScreen + offsetVec;
      final p2 = footScreen + offsetVec;
      return _dimensionLabelPlacement(p1, p2, labelOffset).labelCenter;
    case PointOnLineConstraintDto c:
      // Same "single Point, no natural second anchor" shape as Coincident's
      // own case above, just with the pair collapsed to one Point id -
      // [_pointPairMidpointScreen] already handles two-identical-anchors
      // via the same nudge [SketchController._pointGlyphLabel]'s own
      // anchorA==anchorB does for painting, so hit-testing and painting can
      // never drift apart here.
      final base = _pointPairMidpointScreen(controller, transform, c.pointId, c.pointId);
      return base == null ? null : base + labelOffset;
    case PointOnCircleConstraintDto c:
      final base = _pointPairMidpointScreen(controller, transform, c.pointId, c.pointId);
      return base == null ? null : base + labelOffset;
    case FixedConstraintDto c:
      // Known, narrow gap: this function (and dimensionLabelAt, which
      // calls it once per constraint id) assumes one label center per
      // constraint - true for every other type here, but FixedConstraint
      // is the first to paint N independent glyphs (one per locked Point -
      // see SketchController.constraintOverlayItems' own FixedConstraintDto
      // case). Hit-testing only the first Point's glyph means a tap on any
      // *other* one of a multi-Point Fix's glyphs won't select/delete it
      // this way - Unfix via the ribbon (SketchController.unfixSelected)
      // remains the fully general path regardless of which Point's glyph
      // was tapped, so this is an incompleteness, not a dead end.
      if (c.pointIds.isEmpty) return null;
      final base = _pointPairMidpointScreen(controller, transform, c.pointIds.first, c.pointIds.first);
      return base == null ? null : base + labelOffset;
    case ConcentricConstraintDto c:
      final base = _pointPairMidpointScreen(controller, transform, c.center1PointId, c.center2PointId);
      return base == null ? null : base + labelOffset;
    case EqualRadiusConstraintDto c:
      if (controller.isImplicitEqualRadiusTie(c)) return null;
      final base = _pointPairMidpointScreen(controller, transform, c.center1PointId, c.center2PointId);
      return base == null ? null : base + labelOffset;
    default:
      return null;
  }
}

/// The pixel offset the flat canvas's painters expect for [constraint]'s label ([_SketchPainter]'s and [_constraintLabelCenter]'s
/// `labelOffset`), worked out from where the user placed it.
///
/// A dimension's position is a [DimensionLabelPlacement] in sketch units (so it holds still when the view zooms, and is the same
/// position the 3D view shows), but these painters were written around a pixel offset from their own default layout. Rather than
/// lay every kind out a second time, this converts: it returns the offset that makes the painter's existing layout land on the placed
/// position. A dimension with no placement gets [Offset.zero], which keeps each painter's default exactly as it was. A relationship
/// glyph (V, H, parallel...) has no placement and keeps its session-only pixel offset.
Offset dimensionLabelPixelOffset(
  SketchController controller,
  ViewTransform transform,
  String constraintId,
  ConstraintDto constraint,
) {
  if (!controller.labelUsesPlacement(constraintId)) {
    return controller.labelOffsetForZoom(constraintId, transform.pixelsPerUnit);
  }
  return _placedLabelPixelOffset(controller, transform, constraint, controller.labelPlacementFor(constraintId));
}

/// [dimensionLabelPixelOffset] for an explicit [placement] - also what the dimension being placed ([SketchController.ghostPlacement]) is
/// drawn with, so a preview is laid out exactly as the dimension it becomes.
Offset _placedLabelPixelOffset(
  SketchController controller,
  ViewTransform transform,
  ConstraintDto constraint,
  DimensionLabelPlacement? placement,
) {
  if (placement == null) return Offset.zero;
  if (isLaidOutDimension(constraint)) {
    final at = _pointAtFor(controller);
    final placed = dimensionLayout(constraint, at, placement);
    final standard = dimensionLayout(constraint, at, null);
    if (placed == null || standard == null) return Offset.zero;
    return transform.sketchToScreen(placed.label.$1, placed.label.$2) - transform.sketchToScreen(standard.label.$1, standard.label.$2);
  }
  final ppu = transform.pixelsPerUnit;
  // Sketch (y up) to screen (y down) for a direction.
  Offset screenDir((double, double) d) => Offset(d.$1, -d.$2);

  switch (constraint) {
    case DistanceConstraintDto c:
      if (controller.isRadiusDistanceConstraint(c)) {
        final center = controller.points[c.pointAId];
        final rim = controller.points[c.pointBId];
        if (center == null || rim == null) return Offset.zero;
        final centerScreen = transform.sketchToScreen(center.x, center.y);
        final rimScreen = transform.sketchToScreen(rim.x, rim.y);
        final radiusPixels = c.distance * ppu;
        final defaultDelta = rimScreen - centerScreen;
        final defaultDirection = defaultDelta.distance < 1e-6 ? const Offset(1, 0) : defaultDelta / defaultDelta.distance;
        final rimAngle = math.atan2(rim.y - center.y, rim.x - center.x);
        final angle = rimAngle + (placement.angle ?? 0.0) * math.pi / 180.0;
        final legPixels = placement.leg != null ? placement.leg! * ppu : _radialLegLength;
        final wanted = centerScreen + screenDir((math.cos(angle), math.sin(angle))) * (radiusPixels + legPixels);
        return wanted - (centerScreen + defaultDirection * (radiusPixels + _radialLegLength));
      }
      final ellipseAxis = controller.ellipseAxisForDistanceConstraint(c);
      final a = controller.points[ellipseAxis?.$1 ?? c.pointAId];
      final b = controller.points[ellipseAxis?.$2 ?? c.pointBId];
      if (a == null || b == null) return Offset.zero;
      return _linearLabelPixelOffset(transform, (a.x, a.y), (b.x, b.y), c.orientation, placement);
    case PointLineDistanceConstraintDto c:
      final point = controller.points[c.pointId];
      final foot = controller.pointLineFootFor(c);
      if (point == null || foot == null) return Offset.zero;
      return _linearLabelPixelOffset(transform, (point.x, point.y), foot, null, placement);
    case LineDistanceConstraintDto c:
      final midA = _lineMidpointScreenFor(controller, transform, c.line1Id);
      final endpointsA = _lineEndpointsScreenFor(controller, transform, c.line1Id);
      final endpointsB = _lineEndpointsScreenFor(controller, transform, c.line2Id);
      if (midA == null || endpointsA == null || endpointsB == null) return Offset.zero;
      final dirA = endpointsA.$2 - endpointsA.$1;
      final lengthA = dirA.distance;
      if (lengthA < 1e-6) return Offset.zero;
      final alongA = dirA / lengthA;
      final perpToA = Offset(-dirA.dy, dirA.dx) / lengthA;
      final toLineB = endpointsB.$1 - midA;
      final t = toLineB.dx * perpToA.dx + toLineB.dy * perpToA.dy;
      if (t.abs() < 1e-6) return Offset.zero;
      // The connector runs from line 1 towards line 2; the label slides along it.
      final tangent = perpToA * (t < 0 ? -1.0 : 1.0);
      final slide = placement.offset != null ? placement.offset! * ppu - _defaultDimensionOffset : 0.0;
      return alongA * slide + tangent * ((placement.along ?? 0.0) * ppu);
    case AngleConstraintDto c:
      final midA = _lineMidpointScreenFor(controller, transform, c.line1Id);
      final midB = _lineMidpointScreenFor(controller, transform, c.line2Id);
      final endpointsA = _lineEndpointsScreenFor(controller, transform, c.line1Id);
      final endpointsB = _lineEndpointsScreenFor(controller, transform, c.line2Id);
      if (midA == null || midB == null || endpointsA == null || endpointsB == null) return Offset.zero;
      final intersection = _lineIntersectionScreen(endpointsA.$1, endpointsA.$2, endpointsB.$1, endpointsB.$2);
      final refDistance = (midB - midA).distance;
      if (intersection == null ||
          (refDistance > 1e-6 &&
              ((intersection - midA).distance > refDistance * _maxAngleIntersectionRelativeDistance ||
                  (intersection - midB).distance > refDistance * _maxAngleIntersectionRelativeDistance))) {
        return Offset.zero; // The painter's plain-chip fallback: no arc to place.
      }
      final directions = _angleScreenDirections(
        controller,
        transform,
        c.line1Id,
        c.line2Id,
        valueDegrees: c.angleDegrees,
        quadrant: c.quadrant,
      );
      final line1 = controller.lines[c.line1Id], line2 = controller.lines[c.line2Id];
      if (directions == null || line1 == null || line2 == null || placement.radius == null) return Offset.zero;
      final (dir1, dir2) = directions;
      final bisector = dir1 + dir2;
      final bisectorDirection = bisector.distance < 1e-6 ? Offset(-dir1.dy, dir1.dx) : bisector / bisector.distance;
      // The painter puts the label on the arc in the direction of (vertex + bisector * default radius + offset), at that distance, so
      // the offset is simply from that default point to the placed label (laid out in sketch units by the shared resolver).
      SketchPoint? at(String id) {
        final point = controller.points[id];
        return point == null ? null : (point.x, point.y);
      }

      final a1 = at(line1.startPointId), a2 = at(line1.endPointId), b1 = at(line2.startPointId), b2 = at(line2.endPointId);
      if (a1 == null || a2 == null || b1 == null || b2 == null) return Offset.zero;
      final label = LabelDragResolver.angleLabelCenter(
        line1Start: a1,
        line1End: a2,
        line2Start: b1,
        line2End: b2,
        placement: DimensionLabelPlacement(
          radius: math.max(placement.radius!, _minDimensionOffsetMagnitude / ppu),
          along: placement.along,
        ),
        valueDegrees: c.angleDegrees,
        quadrant: c.quadrant,
      );
      if (label == null) return Offset.zero;
      return transform.sketchToScreen(label.$1, label.$2) - (intersection + bisectorDirection * _angleGhostArcRadiusPixels);
    default:
      return Offset.zero;
  }
}

/// [dimensionLabelPixelOffset] for a linear dimension between sketch points [a] and [b] (a point and a foot, for a point-to-line one).
Offset _linearLabelPixelOffset(
  ViewTransform transform,
  (double, double) a,
  (double, double) b,
  String? orientation,
  DimensionLabelPlacement placement,
) {
  final ppu = transform.pixelsPerUnit;
  final aScreen = transform.sketchToScreen(a.$1, a.$2);
  final bScreen = transform.sketchToScreen(b.$1, b.$2);
  final alongPixels = (placement.along ?? 0.0) * ppu;
  switch (orientation) {
    case 'vertical':
      // Line at x = max(a.x, b.x) + offset, so its distance from the rightmost point is offset; the label slides up (screen -y).
      final slide = placement.offset != null ? placement.offset! * ppu - _defaultDimensionOffset : 0.0;
      return Offset(slide, -alongPixels);
    case 'horizontal':
      // Line at y = max(a.y, b.y) + offset; the painter measures down from the lowest point, which is the smaller y.
      final minY = math.min(a.$2, b.$2);
      final maxY = math.max(a.$2, b.$2);
      final distance = placement.offset != null ? (minY - maxY - placement.offset!) * ppu : _defaultDimensionOffset;
      return Offset(alongPixels, distance - _defaultDimensionOffset);
  }
  final delta = bScreen - aScreen;
  final length = delta.distance;
  if (length < 1e-6) return Offset.zero;
  final frame = LabelDragResolver.linearFrame(a, b);
  if (frame == null) return Offset.zero;
  final normal = _canonicalPerpendicular(delta);
  final tangent = delta / length;
  var slide = 0.0;
  if (placement.offset != null) {
    final wantedNormal = Offset(frame.$2.$1, -frame.$2.$2) * (placement.offset! * ppu);
    final distance = wantedNormal.dx * normal.dx + wantedNormal.dy * normal.dy;
    slide = distance - _defaultDimensionOffset;
  }
  return normal * slide + tangent * alongPixels;
}

/// Where [constraintId]'s label is drawn on the flat canvas, in screen pixels - null when it is not drawn (hidden, or its geometry is missing).
/// Public so the tests can check a placed label ends up where the user put it.
Offset? dimensionLabelCenterScreen(SketchController controller, ViewTransform transform, String constraintId) {
  final constraint = controller.constraints[constraintId];
  if (constraint == null) return null;
  return _constraintLabelCenter(
    controller,
    transform,
    constraint,
    dimensionLabelPixelOffset(controller, transform, constraintId, constraint),
  );
}

/// Bug report 2026-12-16 W1: a linked offset's ONE dimension on the flat canvas, from [SketchController.offsetGroupLabel]'s two sketch points: the
/// measured points ([a], [b]), the dimension line ([p1]-[p2]) set off by the default distance as every linear dimension's is, and the label's
/// centre. Shared by the painter and [dimensionLabelAt] so a tap always finds the label where it is drawn. No saved placement: the backend keeps
/// none for a group yet (plan, "W1a as built", known limits).
({Offset a, Offset b, Offset p1, Offset p2, Offset labelCenter})? offsetGroupLabelScreenGeometry(
  ViewTransform transform,
  (double, double) anchorA,
  (double, double) anchorB,
) {
  final a = transform.sketchToScreen(anchorA.$1, anchorA.$2);
  final b = transform.sketchToScreen(anchorB.$1, anchorB.$2);
  final delta = b - a;
  if (delta.distance < 1e-6) return (a: a, b: b, p1: a, p2: b, labelCenter: a);
  final normal = _canonicalPerpendicular(delta);
  final offsetVec = normal * _dimensionOffsetDistance(normal, Offset.zero);
  final p1 = a + offsetVec;
  final p2 = b + offsetVec;
  return (a: a, b: b, p1: p1, p2: p2, labelCenter: _dimensionLabelPlacement(p1, p2, Offset.zero).labelCenter);
}

/// The id of whichever currently-rendered Constraint's label [canvasPos]
/// landed within [radius] of, or null if it missed all of them - see
/// [_constraintLabelCenter]'s own doc comment on how [SketchController.
/// labelOffsetFor] (Stage 15 item 2) is folded in, so this never disagrees
/// with where [_SketchPainter] actually draws it after a drag. Public
/// (unlike its sibling hit-testers in this file) so it's directly
/// unit-testable without pumping a real widget tree - see
/// [SketchCanvasState._handleDragModeTap], which checks this first,
/// ahead of a Point/Line grab.
String? dimensionLabelAt(
  SketchController controller,
  ViewTransform transform,
  Offset canvasPos,
  double radius,
) {
  // The nearest label within [radius], not the first in the map's order: a dimension's text and a relationship glyph
  // (H, V, parallel) can sit within one touch target of each other, and the one under the pointer should win.
  String? best;
  var bestDistance = double.infinity;
  for (final entry in controller.constraints.entries) {
    final labelOffset = dimensionLabelPixelOffset(controller, transform, entry.key, entry.value);
    final actual = _constraintLabelCenter(controller, transform, entry.value, labelOffset);
    if (actual == null) continue;
    final distance = (canvasPos - actual).distance;
    if (distance <= radius && distance < bestDistance) {
      best = entry.key;
      bestDistance = distance;
    }
  }
  // W1: a linked offset's label answers with its group's id.
  for (final label in controller.offsetGroupLabels) {
    final geometry = offsetGroupLabelScreenGeometry(transform, label.anchorA, label.anchorB);
    if (geometry == null) continue;
    final distance = (canvasPos - geometry.labelCenter).distance;
    if (distance <= radius && distance < bestDistance) {
      best = label.id;
      bestDistance = distance;
    }
  }
  return best;
}

/// The id of whichever currently-rendered Constraint's label
/// [screenPosition] landed on, or null if it missed all of them - see
/// [SketchCanvasState._dispatchTap]. Reuses [_ghostHitRadiusPixels]'s
/// touch target, same generous tolerance as ghost-label hit-testing.
String? _constraintIdAt(SketchController controller, ViewTransform transform, Offset screenPosition) {
  return dimensionLabelAt(controller, transform, screenPosition, _ghostHitRadiusPixels);
}

/// The inline value-entry box for whichever ghost is currently
/// [SketchController.activeGhostKey] (Stage 13 item 5) - prefilled with the
/// ghost's live geometric value (see [SketchController.currentGhostValue]),
/// confirming via [SketchController.confirmGhostValue] on submit/tap, or
/// dismissing via [SketchController.cancelGhostEdit]. Public (P44b) so the
/// embedded 3D Orbit View (`sketch_screen.dart`, via `PartViewport.
/// activeConstraintOverlayItemBuilder`) can reuse this exact widget with
/// its own screen-space anchor, rather than duplicating it - only [anchor]
/// itself differs between the two call sites (flat [ViewTransform]-derived
/// vs 3D camera-projection-derived), everything else here is renderer-
/// agnostic already.
class GhostValueEditor extends StatefulWidget {
  final SketchController controller;
  final DimensionGhost ghost;
  final Offset anchor;

  const GhostValueEditor({
    super.key,
    required this.controller,
    required this.ghost,
    required this.anchor,
  });

  @override
  State<GhostValueEditor> createState() => _GhostValueEditorState();
}

class _GhostValueEditorState extends State<GhostValueEditor> {
  late final TextEditingController _text;
  final FocusNode _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    final current = widget.controller.currentGhostValue(widget.ghost);
    final text = current == null ? '' : dimensionValueText(current);
    // On-device feedback ("the current dimension should be highlighted so
    // the user can immediately type over it"): pre-selecting the whole
    // value (not just prefilling it with the cursor at the end, as before)
    // means the very first keystroke replaces it outright - same fix
    // applied to `sketch_ribbon.dart`'s `_ConstraintValueEditor`, the other
    // place a confirmed dimension's value gets re-edited.
    _text = TextEditingController(text: text)
      ..selection = TextSelection(baseOffset: 0, extentOffset: text.length);
  }

  @override
  void dispose() {
    _text.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  // Releasing focus explicitly before the controller call below removes
  // this whole widget (activeGhostKey reverting to null) avoids a Flutter
  // framework race where a still-focused TextField is unmounted before its
  // Focus dependents are cleaned up, which trips the
  // '_dependents.isEmpty' assertion in framework.dart. unfocus() only
  // *schedules* that focus change though - FocusManager applies it during
  // the next frame's pre-build phase, so the controller call that removes
  // this widget (via notifyListeners() triggering the AnimatedBuilder in
  // [SketchCanvas] that owns this editor) is deferred to a post-frame
  // callback, guaranteeing a full frame elapses first rather than racing
  // the focus-change application within the same frame.
  void _confirm() {
    final value = double.tryParse(_text.text);
    if (value == null) return;
    _focusNode.unfocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.controller.confirmGhostValue(widget.ghost.key, value);
    });
  }

  void _cancel() {
    _focusNode.unfocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.controller.cancelGhostEdit();
    });
  }

  @override
  Widget build(BuildContext context) {
    final template = widget.ghost.template;
    final angular = widget.ghost.kind == GhostKind.angle || (template != null && isAngularDimension(template));
    final suffix = angular ? '°' : 'mm';
    return Positioned(
      left: widget.anchor.dx - 70,
      top: widget.anchor.dy + 14,
      child: Material(
        elevation: 4,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 72,
                child: TextField(
                  controller: _text,
                  focusNode: _focusNode,
                  autofocus: true,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(isDense: true, suffixText: suffix),
                  onSubmitted: (_) => _confirm(),
                ),
              ),
              IconButton(
                tooltip: 'Confirm',
                icon: SvgPicture.asset(
                  'assets/icons/dimbar/dimbar_confirm.svg',
                  width: 24,
                  height: 24,
                  colorFilter: ColorFilter.mode(
                    Theme.of(context).colorScheme.onSurface,
                    BlendMode.srcIn,
                  ),
                ),
                onPressed: _confirm,
              ),
              IconButton(
                tooltip: 'Cancel',
                icon: SvgPicture.asset(
                  'assets/icons/dimbar/dimbar_exit.svg',
                  width: 24,
                  height: 24,
                  colorFilter: ColorFilter.mode(
                    Theme.of(context).colorScheme.onSurface,
                    BlendMode.srcIn,
                  ),
                ),
                onPressed: _cancel,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SketchPainter extends CustomPainter {
  final SketchController controller;
  final ViewTransform transform;
  final List<((double, double), (double, double))> referenceGhostSegments;
  final List<(String, int, double, double)> referenceGhostVertices;
  final List<(String, int, (double, double), (double, double))> referenceGhostEdges;
  final bool referenceBodyHidden;
  final bool labelsVisible;
  final Color canvasColor;
  final double canvasOpacity;

  /// Desktop input D1: skip the crosshair while a mouse drives the cursor -
  /// the system cursor is already drawn at the same spot.
  final bool hideCrosshair;

  _SketchPainter({
    required this.controller,
    required this.transform,
    this.referenceGhostSegments = const [],
    this.referenceGhostVertices = const [],
    this.referenceGhostEdges = const [],
    this.referenceBodyHidden = false,
    this.labelsVisible = true,
    this.canvasColor = SketchCanvas.defaultColor,
    this.canvasOpacity = 1.0,
    this.hideCrosshair = false,
  });

  /// Stage 12 item 9's ghost wireframe color - faint and thinner than every
  /// real entity, so the existing solid always reads as a reference, never
  /// as something editable in this Sketch.
  static const Color _referenceGhostColor = Color(0xFF444444);

  /// Idle-state hoverable/selectable highlight colors - deliberately
  /// distinct from each other and from every "in progress" drawing color
  /// (green/deepOrange/indigo) used elsewhere in this painter.
  static const Color _hoverColor = Colors.amber;
  static const Color _selectedColor = Colors.purple;
  // Reference-identity overhaul: a reference Point whose body corner is lost / may have moved.
  static const Color _lostReferenceColor = Color(0xFFD32F2F);
  static const Color _movedReferenceColor = Color(0xFFF57C00);

  /// Drag-mode's "currently grabbed" highlight - the entity a tap has
  /// picked up (see [SketchController.isEntityGrabbed]) while its cursor is
  /// hidden (see this painter's cursor-visibility check), so it needs to
  /// read as unambiguously "this is what's about to move" - distinct from
  /// both selected (purple) and hover (amber) and given priority over them.
  static const Color _grabbedColor = Colors.orangeAccent;

  /// The crosshair's color while [SketchMode.draw] is active - distinct
  /// from [_selectCursorColor] so the cursor itself signals "you are
  /// sketching right now" independent of any toolbar/mode-label text.
  static const Color _sketchingCursorColor = Colors.green;
  static const Color _selectCursorColor = Colors.red;

  /// Construction-only Line/Circle color (Stage 12 item 7) - dashed,
  /// everywhere this painter draws entities, so it stays visually distinct
  /// from solid geometry at a glance.
  static const Color _constructionColor = Color(0xFF4A90D9);

  /// DIDSA-VR plan, phase 2: the colour of a reference helper (the sketch's plumbing to the part's own corner / edge / hole, [SketchController.isReferenceHelper]):
  /// the part's own geometry lit a little, thin and solid, with no handles. Shared with the 3D overlay so the two renderings agree.
  static const Color referenceHelperColor = Color(0xFF8CCBFF);

  /// Phase 3 (3.1): a Line/Circle/Point whose defining Points are all fully
  /// constrained (see [SketchController.isEntityFullyConstrained]) - deliberately a darker green than
  /// [_sketchingCursorColor]'s plain green (the draw-mode cursor) or the
  /// origin marker's "snapping" green, both unrelated signals, so none of
  /// the three read as the same thing. Bug-fix round: nudged a shade
  /// brighter than the original 0xFF1B5E20 per on-device feedback ("a
  /// touch more green").
  static const Color _fullyConstrainedColor = Color(0xFF2E7D32);

  /// Phase 3: a Line/Circle/Point that is *not* fully constrained and
  /// *not* flagged as over-constrained either - plain "still has freedom",
  /// replacing the old sketch-wide-only black/blueGrey split (Prompt B item
  /// B5) now that per-entity colouring covers that role instead.
  ///
  /// On-device feedback ("lines need higher contrast - link their colour
  /// to the background colour"): a single fixed charcoal (the old
  /// `0xFF36454F`) read as low-contrast against some [canvasColor] choices.
  /// Derived from [canvasColor]'s own estimated brightness instead - the
  /// same light/dark threshold Flutter's own `ThemeData` uses for
  /// on-primary-color text - so a dark canvas gets white lines and a light
  /// one gets black lines, never a mid-tone that can wash out against
  /// either.
  Color get _unconstrainedColor => ThemeData.estimateBrightnessForColor(canvasColor) == Brightness.light
      ? Colors.black
      : Colors.white;

  /// Phase 3 (3.2): a Line/Circle/Point implicated by an over-constrained
  /// (redundant/conflicting) Constraint cluster, or by one of the other
  /// red sources [SketchController.isPointForcedOverConstrained] combines
  /// (a backend solve failure, or a structurally-degenerate Constraint
  /// combination - see that method's doc comment) - a slightly deeper red
  /// than [_selectCursorColor]'s plain red (an unrelated cursor color), so
  /// it reads as a deliberate warning rather than incidentally the same
  /// shade.
  static const Color _overConstrainedColor = Color(0xFFB71C1C);

  /// Technical-drawing-norms pass: a real measured dimension's line/
  /// extension-line/arrowhead geometry (Distance, Radius/Diameter,
  /// LineDistance, Angle, PointLineDistance - every case [_paintDimensionOverlays]
  /// passes `plainBlackText: true` for) now reads as plain black, matching
  /// ISO 128/ASME Y14.2 convention (a dimension line is a thin black line,
  /// not a status color) - distinct from [_constraintBadgeColor] below,
  /// which stays the original amber for the value-less relationship badges
  /// (V/H/Coincident/Parallel/etc.) that have no real technical-drawing
  /// equivalent to match and are meant to read as a status indicator, not a
  /// measurement.
  static const Color _dimensionLineColor = Colors.black;

  /// Stage 12 item 10's original dimension-overlay color, now scoped to
  /// just the value-less constraint badges - see [_dimensionLineColor]'s
  /// own doc comment for why real dimensions no longer share this color.
  static const Color _constraintBadgeColor = Color(0xFFF5A623);

  /// Stage 13 item 5/6's ghost-dimension colors: dashed grey by default,
  /// blue for the ghost currently being edited, dimmer grey for the
  /// unchosen ghost in a V/H or radius/diameter pair while the other one is
  /// being edited.
  static const Color _ghostActiveColor = Color(0xFF4A90D9);
  static const Color _ghostPreviewColor = Color(0xFF4A90D9);

  /// Sketcher global size-down: every point/line/label size below is
  /// centralized here (rather than scattered magic numbers) specifically so
  /// it's a one-line change to re-tune after on-device feedback - the
  /// values below are a first pass, not final. All shrunk from their prior
  /// values (noted per-constant) in response to feedback that the sketcher
  /// felt oversized generally, independent of the touch hit-radius (which
  /// stays deliberately more generous than the visual size for touchability
  /// - see [SketchController.minTapHitRadiusPixels]/[SketchController.pointHitRadiusMultiplier]).
  // On-device feedback ("Points should be visible with a diameter slightly
  // larger than the sketch line width"): a plain Point's own diameter
  // (2 * _pointRadius) is derived from _lineStrokeWidth rather than a bare
  // constant, so the two stay in the intended relationship if either is
  // tuned again later. Bug fix: the first pass at this (0.65x, diameter
  // ~1.3x the line width) turned out too subtle on-device ("I still can't
  // see any points") - bumped to a still-modest but clearly legible margin.
  // The emphasis/selected/snapping states keep the exact same multiples of
  // the base radius this file already had (1.5x/1.67x/2.33x) - still
  // visually distinct while scaling together.
  static const double _pointRadius = _lineStrokeWidth * 1.1; // diameter ~2.2x the line width
  static const double _pointRadiusEmphasis = _pointRadius * 1.5; // chain-start/circle-center/hover
  static const double _pointRadiusSelected = _pointRadius * (5.0 / 3.0);
  static const double _pointRadiusSnapping = _pointRadius * (7.0 / 3.0); // chain-start snap-to-close
  static const double _lineStrokeWidth = 1.8; // was 2, then 1.5 (on-device feedback: "increase line thickness for sketch lines slightly")
  static const double _lineStrokeWidthEmphasis = 2.7; // was 3, then 2.25 (selected/hover) - same 1.5x ratio to _lineStrokeWidth
  static const double _originHalfSize = 5.0; // was 7
  static const double _originHalfSizeSnapping = 7.0; // was 10
  static const double _dimensionFontSize = 9.5; // was 11
  // On-device feedback ("what font options are available for dimension
  // text? anything more suiting technical drawing?"): dimension/constraint
  // labels previously had no fontFamily at all (bare platform default) -
  // Lekton (SIL OFL, bundled via pubspec.yaml, see
  // assets/fonts/Lekton/OFL.txt) is a monospace face with a clean,
  // technical/blueprint feel, and its fixed-width digits keep dimension
  // values visually aligned - same choice as the embedded 3D viewport's own
  // `sketch_constraint_overlay.dart`.
  static const String _dimensionFontFamily = 'Lekton';
  static const double _snapHighlightPointRadius = 3.0; // was 4 (snap/coincident highlight base)
  static const double _midpointSnapIndicatorRadius = 6.5; // was 9

  /// Technical-drawing-norms pass: a dimension/extension/leader line reads
  /// thinner than the entity lines it measures - about 3/4 of
  /// [_lineStrokeWidth] - so it's visually subordinate to the geometry,
  /// matching standard technical-drawing weight hierarchy (dimension lines
  /// thinner than visible/object lines). Was a bare `1` duplicated at every
  /// dimension paint call site; centralized here like every other constant
  /// in this block.
  static const double _dimensionStrokeWidth = _lineStrokeWidth * 0.75;

  /// The colour a world axis Line is drawn in: the 3D triad's (X red, Y green, Z blue).
  static Color worldAxisColor(String axis) => switch (axis) {
        'x' => triadColorX,
        'y' => triadColorY,
        _ => triadColorZ,
      };

  /// docs/origin-scope.md D2 / 5.4: every world axis Line drawn edge to edge of the canvas at any zoom, thin and dashed in its axis colour
  /// (selected / hovered: the usual highlight colours, a little thicker). The stored Line is a short segment from the origin Point to its tip;
  /// only its direction is used here, and its tip is never drawn.
  void _paintWorldAxisLines(
    Canvas canvas,
    Size size,
    SketchSelection? hovered,
    bool Function(SelectionKind kind, String id) isSelected,
  ) {
    for (final MapEntry(key: axis, value: lineId) in controller.worldAxisLines.entries) {
      final line = controller.lines[lineId];
      if (line == null) continue;
      final start = controller.points[line.startPointId];
      final end = controller.points[line.endPointId];
      if (start == null || end == null) continue;
      final a = transform.sketchToScreen(start.x, start.y);
      final b = transform.sketchToScreen(end.x, end.y);
      final length = (b - a).distance;
      if (length < 1e-9) continue;
      final direction = (b - a) / length;
      // Far enough either way to cross the whole canvas wherever the origin is (on screen or not).
      final centre = Offset(size.width / 2, size.height / 2);
      final reach = (a - centre).distance + size.longestSide + 1;
      final selected = isSelected(SelectionKind.line, lineId);
      final isHovered = hovered?.kind == SelectionKind.line && hovered!.id == lineId;
      final paint = Paint()
        ..color = selected
            ? _selectedColor
            : isHovered
                ? _hoverColor
                : worldAxisColor(axis)
        ..strokeWidth = selected || isHovered ? _lineStrokeWidthEmphasis : 1.0;
      _drawDashedLine(canvas, a - direction * reach, a + direction * reach, paint);
    }
  }

  /// Draws [start]-to-[end] as a dashed segment - used for construction
  /// Lines. There's no dashed-stroke primitive on [Canvas]/[Paint], so this
  /// walks the segment in fixed-length on/off increments by hand.
  void _drawDashedLine(Canvas canvas, Offset start, Offset end, Paint paint) {
    const dashLength = 6.0;
    const gapLength = 4.0;
    final total = (end - start).distance;
    if (total == 0) return;
    final direction = (end - start) / total;
    var travelled = 0.0;
    while (travelled < total) {
      final dashEnd = math.min(travelled + dashLength, total);
      canvas.drawLine(start + direction * travelled, start + direction * dashEnd, paint);
      travelled += dashLength + gapLength;
    }
  }

  /// Draws a dashed circle outline - used for construction Circles. Walks
  /// the circumference in fixed-angle on/off arc increments, mirroring
  /// [_drawDashedLine]'s fixed-length approach (an arc-length-based dash
  /// would vary the angular step with radius, which isn't needed here).
  void _drawDashedCircle(Canvas canvas, Offset center, double radiusPixels, Paint paint) {
    if (radiusPixels <= 0) return;
    const dashAngle = 0.12; // radians
    const gapAngle = 0.08;
    var angle = 0.0;
    while (angle < 2 * math.pi) {
      final sweep = math.min(dashAngle, 2 * math.pi - angle);
      final path = Path()
        ..addArc(
          Rect.fromCircle(center: center, radius: radiusPixels),
          angle,
          sweep,
        );
      canvas.drawPath(path, paint);
      angle += dashAngle + gapAngle;
    }
  }

  /// Draws a dashed oval outline within [rect] - used for construction
  /// Ellipses, mirroring [_drawDashedCircle]'s fixed-angle dash walk
  /// exactly, generalized from a circular to an elliptical bounding rect
  /// (`Path.addArc` already supports either - a circle is just the
  /// special case of an oval with equal width/height).
  void _drawDashedOval(Canvas canvas, Rect rect, Paint paint) {
    const dashAngle = 0.12; // radians
    const gapAngle = 0.08;
    var angle = 0.0;
    while (angle < 2 * math.pi) {
      final sweep = math.min(dashAngle, 2 * math.pi - angle);
      final path = Path()..addArc(rect, angle, sweep);
      canvas.drawPath(path, paint);
      angle += dashAngle + gapAngle;
    }
  }

  /// Draws an arbitrary [path] (e.g. a Spline's own multi-segment cubic
  /// curve) dashed - unlike the fixed-angle walks
  /// [_drawDashedCircle]/[_drawDashedArc]/[_drawDashedOval] use (each
  /// shape's own simple parametrization makes an angle-based walk
  /// natural), a Spline has no single parametrization to walk like that,
  /// so this instead uses `Path.computeMetrics()` - Flutter's own
  /// arc-length-based sub-path extraction - to walk fixed *lengths*
  /// instead, the same on/off dash rhythm in spirit.
  void _drawDashedPath(Canvas canvas, Path path, Paint paint) {
    const dashLength = 6.0;
    const gapLength = 4.0;
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final end = math.min(distance + dashLength, metric.length);
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance += dashLength + gapLength;
      }
    }
  }

  /// Draws a dashed arc outline (a construction Arc's version of
  /// [_drawDashedCircle]) - walks [startAngle]/[sweepAngle] (both already
  /// in Flutter's `Canvas.drawArc` convention - see [_arcScreenAngles]) in
  /// fixed-angle on/off increments, honoring [sweepAngle]'s sign so a
  /// negative (CCW-on-screen) sweep dashes in the same direction the solid
  /// version would draw.
  void _drawDashedArc(Canvas canvas, Rect rect, double startAngle, double sweepAngle, Paint paint) {
    const dashAngle = 0.12; // radians
    const gapAngle = 0.08;
    final direction = sweepAngle < 0 ? -1.0 : 1.0;
    final totalSweep = sweepAngle.abs();
    var travelled = 0.0;
    while (travelled < totalSweep) {
      final segment = math.min(dashAngle, totalSweep - travelled);
      final path = Path()..addArc(rect, startAngle + direction * travelled, direction * segment);
      canvas.drawPath(path, paint);
      travelled += dashAngle + gapAngle;
    }
  }

  /// The [Canvas.drawArc] `(startAngle, sweepAngle)` pair that renders the
  /// arc from ([startX], [startY]) to ([endX], [endY]) around
  /// ([centerX], [centerY]) exactly matching the sketch's own CCW-in-local-
  /// space convention (see the backend's `app.sketch.models.Arc`
  /// docstring) - Flutter's angle convention (0 = +X, positive = clockwise
  /// on a Y-down canvas) is the mirror image of that (Y-up, positive =
  /// counter-clockwise), so both angles are negated here to undo
  /// [ViewTransform.sketchToScreen]'s Y-flip.
  (double, double) _arcScreenAngles(
    double centerX,
    double centerY,
    double startX,
    double startY,
    double endX,
    double endY,
  ) {
    final startAngle = math.atan2(startY - centerY, startX - centerX);
    final endAngle = math.atan2(endY - centerY, endX - centerX);
    final sweep = normalizeSketchAngle(endAngle - startAngle);
    return (-startAngle, -sweep);
  }

  /// [_arcScreenAngles]'s elliptical analogue: (start, end) are converted
  /// to the ellipse's own *parametric* angle (matching the backend's
  /// `EllipseArc.local_angle` and [SketchController._ellipseParametricAngle]
  /// - not a plain polar `atan2`, since the caller has already rotated the
  /// canvas into the ellipse's own local frame via `canvas.rotate(-rotation)`
  /// before drawing the returned angles against a plain axis-aligned oval)
  /// before the same negate-for-screen-Y-flip [_arcScreenAngles] itself
  /// applies.
  (double, double) _ellipseArcScreenAngles(
    double centerX,
    double centerY,
    double majorX,
    double majorY,
    double minorRadius,
    double startX,
    double startY,
    double endX,
    double endY,
  ) {
    final majorRadius = math.sqrt(math.pow(majorX - centerX, 2) + math.pow(majorY - centerY, 2));
    final rotation = math.atan2(majorY - centerY, majorX - centerX);
    double localAngle(double x, double y) {
      final dx = x - centerX, dy = y - centerY;
      final cosR = math.cos(-rotation), sinR = math.sin(-rotation);
      final lx = dx * cosR - dy * sinR;
      final ly = dx * sinR + dy * cosR;
      return math.atan2(ly / minorRadius, lx / majorRadius);
    }

    final startAngle = localAngle(startX, startY);
    final endAngle = localAngle(endX, endY);
    final sweep = normalizeSketchAngle(endAngle - startAngle);
    return (-startAngle, -sweep);
  }

  /// Stage 12 item 10: renders every Constraint in [SketchController.constraints]
  /// as a render-only overlay - there is no client-side UI to create or edit
  /// a Distance/Angle value yet (the backend has no PATCH endpoint for
  /// constraint values), so these are display-only, dispatched by runtime
  /// type since [ConstraintDto] isn't a sealed hierarchy.
  /// DIDSA-VR plan, phase 3: the sketch's persistent reference (driven) dimensions: a thin quiet leader between what each measures and its value in brackets
  /// at the middle, `(12.5)`. They never drive, so nothing here is draggable. The 3D overlay draws the same ([ReferenceDimensionItem]).
  void _paintReferenceDimensions(Canvas canvas) {
    const quiet = Color(0xFF6B8AA6);
    for (final label in controller.referenceDimensionLabels) {
      final a = transform.sketchToScreen(label.anchorA.$1, label.anchorA.$2);
      final b = transform.sketchToScreen(label.anchorB.$1, label.anchorB.$2);
      canvas.drawLine(a, b, Paint()..color = quiet..strokeWidth = _lineStrokeWidth * 0.5);
      _drawDimensionLabel(canvas, (a + b) / 2, label.text, quiet, plainBlackText: true);
    }
  }

  /// Bug report 2026-12-16 W1: each linked offset's ONE dimension, at its first member (see [offsetGroupLabelScreenGeometry]); selected like any
  /// other dimension.
  void _paintOffsetGroupDimensions(Canvas canvas) {
    final selectionSet = controller.selectionSet;
    for (final label in controller.offsetGroupLabels) {
      final geometry = offsetGroupLabelScreenGeometry(transform, label.anchorA, label.anchorB);
      if (geometry == null) continue;
      final selected = selectionSet.any((s) => s.kind == SelectionKind.constraint && s.id == label.id);
      final color = selected ? _selectedColor : _dimensionLineColor;
      final dimPaint = Paint()
        ..color = color
        ..strokeWidth = _dimensionStrokeWidth;
      if ((geometry.b - geometry.a).distance >= 1e-6) {
        _drawExtensionLine(canvas, geometry.a, geometry.p1, dimPaint);
        _drawExtensionLine(canvas, geometry.b, geometry.p2, dimPaint);
        canvas.drawLine(geometry.p1, geometry.p2, dimPaint);
        _drawDimensionArrows(canvas, geometry.p1, geometry.p2, color);
      }
      _drawDimensionLabel(canvas, geometry.labelCenter, label.text, color, plainBlackText: true);
    }
  }

  void _paintDimensionOverlays(Canvas canvas) {
    final selectionSet = controller.selectionSet;
    for (final entry in controller.constraints.entries) {
      final isSelected =
          selectionSet.any((s) => s.kind == SelectionKind.constraint && s.id == entry.key);
      // Two colors sharing the same selected override - see
      // _dimensionLineColor's own doc comment for why measurements and
      // badges no longer share one unselected color.
      final dimensionColor = isSelected ? _selectedColor : _dimensionLineColor;
      final badgeColor = isSelected ? _selectedColor : _constraintBadgeColor;
      final labelOffset = dimensionLabelPixelOffset(controller, transform, entry.key, entry.value);
      switch (entry.value) {
        case DistanceConstraintDto c:
          // Cardinal-point axis constraints are pure solver plumbing (see
          // SketchController.isCardinalAxisConstraint) - never drawn.
          if (controller.isCardinalAxisConstraint(c)) break;
          // Auto-created radius/diameter/axis dimensions stay hidden until
          // the user explicitly confirms a value - `provisional` is the
          // solver-authoritative signal for exactly that (see
          // DistanceConstraintDto.provisional's own doc comment); the
          // backend clears it the moment update_constraint_value runs.
          if (c.provisional) break;
          if (controller.isRadiusDistanceConstraint(c)) {
            _paintRadiusDiameterDimension(
              canvas,
              c,
              dimensionColor,
              labelOffset,
              controller.showsDiameterFor(entry.key),
            );
          } else {
            _paintDistanceDimension(canvas, c, dimensionColor, labelOffset);
          }
        case VerticalConstraintDto c:
          _paintAxisIndicator(canvas, c.pointAId, c.pointBId, 'V', badgeColor, labelOffset);
        case HorizontalConstraintDto c:
          _paintAxisIndicator(canvas, c.pointAId, c.pointBId, 'H', badgeColor, labelOffset);
        case AngleConstraintDto c:
          // Fix: a Polygon's own auto-created angle ties between consecutive
          // edges are implicit structure, not a user dimension - see
          // [SketchController.isImplicitPolygonEdgeTie]'s own doc comment.
          if (controller.isImplicitPolygonEdgeTie(c.line1Id, c.line2Id)) break;
          _paintAngleDimension(canvas, c, dimensionColor, labelOffset);
        case LineDistanceConstraintDto c:
          _paintLineDistanceDimension(canvas, c, dimensionColor, labelOffset);
        case final ConstraintDto c when isLaidOutDimension(c):
          _paintLaidOutDimension(canvas, c, dimensionColor, labelOffset, dimensionLabelText(c));
        // Stage 23e: every remaining constraint type gets a small label too
        // (AtMidpointConstraintDto stays excluded - see _constraintLabelCenter).
        case CoincidentConstraintDto c:
          _paintAxisIndicator(canvas, c.pointAId, c.pointBId, 'Coinc.', badgeColor, labelOffset);
        case ConcentricConstraintDto c:
          _paintAxisIndicator(canvas, c.center1PointId, c.center2PointId, 'Conc.', badgeColor, labelOffset);
        case EqualRadiusConstraintDto c:
          if (controller.isImplicitEqualRadiusTie(c)) break;
          _paintAxisIndicator(canvas, c.center1PointId, c.center2PointId, '=R', badgeColor, labelOffset);
        case ParallelConstraintDto c:
          _paintTwoLineGlyph(canvas, c.line1Id, c.line2Id, '∥', badgeColor, labelOffset);
        case PerpendicularConstraintDto c:
          if (controller.isImplicitEllipseAxisPerpendicular(c.line1Id, c.line2Id)) break;
          _paintTwoLineGlyph(canvas, c.line1Id, c.line2Id, '⟂', badgeColor, labelOffset);
        case EqualLengthConstraintDto c:
          // Same fix as AngleConstraintDto above - a Polygon's own edges are
          // all implicitly equal-length by construction.
          if (controller.isImplicitPolygonEdgeTie(c.line1Id, c.line2Id)) break;
          _paintTwoLineGlyph(canvas, c.line1Id, c.line2Id, '=', badgeColor, labelOffset);
        case CollinearConstraintDto c:
          _paintTwoLineGlyph(canvas, c.line1Id, c.line2Id, 'Collin.', badgeColor, labelOffset);
        case PointLineDistanceConstraintDto c:
          _paintPointLineDistanceDimension(canvas, c, dimensionColor, labelOffset);
        case PointOnLineConstraintDto c:
          _paintAxisIndicator(canvas, c.pointId, c.pointId, 'Coinc.', badgeColor, labelOffset);
        case PointOnCircleConstraintDto c:
          _paintAxisIndicator(canvas, c.pointId, c.pointId, 'Coinc.', badgeColor, labelOffset);
        case FixedConstraintDto c:
          // One small "Fix" glyph per Point this constraint covers - see
          // SketchController.constraintOverlayItems' own FixedConstraintDto
          // case for the same one-glyph-per-locked-Point reasoning.
          for (final pointId in c.pointIds) {
            _paintAxisIndicator(canvas, pointId, pointId, 'Fix', badgeColor, labelOffset);
          }
        default:
          break;
      }
    }
  }

  /// ISO 129/ASME Y14.5-style extension (witness) line: leaves a small gap
  /// at [from] (the actual measured Point/Line-midpoint - a witness line
  /// conventionally never touches the geometry it measures) and overshoots
  /// slightly past [to] (where it meets the dimension line), instead of
  /// running as a plain edge-to-edge connecting segment.
  static const double _extensionLineGap = 4.0;
  static const double _extensionLineOvershoot = 3.0;

  void _drawExtensionLine(Canvas canvas, Offset from, Offset to, Paint paint) {
    final delta = to - from;
    final length = delta.distance;
    if (length < 1e-6) return;
    final direction = delta / length;
    canvas.drawLine(from + direction * _extensionLineGap, to + direction * _extensionLineOvershoot, paint);
  }

  /// ISO 129/ASME Y14.5-style dimension-line arrowhead: a small filled
  /// triangle with its tip at [tip], pointing along [direction] (a unit
  /// vector pointing outward, away from the dimension line's other end) -
  /// the two arrows on a dimension line point away from each other, tips
  /// touching the extension lines, same as every traditional technical
  /// drawing.
  static const double _arrowheadLength = 8.0;
  static const double _arrowheadHalfWidth = 2.5;

  void _drawArrowhead(Canvas canvas, Offset tip, Offset direction, Color color) {
    final normal = Offset(-direction.dy, direction.dx);
    final base = tip - direction * _arrowheadLength;
    final path = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo((base + normal * _arrowheadHalfWidth).dx, (base + normal * _arrowheadHalfWidth).dy)
      ..lineTo((base - normal * _arrowheadHalfWidth).dx, (base - normal * _arrowheadHalfWidth).dy)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
  }

  /// Draws both outward-pointing arrowheads for a dimension line running
  /// [p1] to [p2] - shared by every dimension overlay with a real
  /// two-extension-line-plus-offset-segment layout.
  void _drawDimensionArrows(Canvas canvas, Offset p1, Offset p2, Color color) {
    final delta = p2 - p1;
    final length = delta.distance;
    if (length < 1e-6) return;
    final unit = delta / length;
    _drawArrowhead(canvas, p1, -unit, color);
    _drawArrowhead(canvas, p2, unit, color);
  }

  /// Draws a small rounded-rect "chip" centered on [center] with [text] -
  /// shared by every dimension overlay below so they all read consistently
  /// against busy sketch geometry.
  ///
  /// On-device feedback: a *confirmed* dimension's value ([plainBlackText])
  /// now reads as plain black text on a near-white chip - unambiguous at a
  /// glance, matching how a real technical drawing renders dimension text -
  /// instead of white-on-[color] (still loud/legible, but read as more of a
  /// status indicator than a measurement). [color] still outlines the chip
  /// (a thin border, not a fill) so the existing orange/purple
  /// unselected/selected signal survives as a subtle cue rather than
  /// disappearing outright. A live *ghost* dimension (still being edited,
  /// not yet confirmed) keeps the original white-on-[color] fill instead -
  /// [plainBlackText] defaults to false, so [_paintGhostDimensions]'s own
  /// call site (the only other caller) is unaffected.
  /// The Unicode diameter sign (U+2300) renders visually smaller/thinner
  /// than digits at the same nominal font size in most fonts (a well-known
  /// typography mismatch) - on-device feedback confirmed it read as
  /// noticeably undersized next to the value it prefixes. Bumped by this
  /// factor whenever [text] starts with it, so the symbol reads as the same
  /// visual size as the digits that follow.
  static const double _diameterSymbolScale = 1.35;

  void _drawDimensionLabel(Canvas canvas, Offset center, String text, Color color,
      {bool plainBlackText = false}) {
    final baseStyle = TextStyle(
      color: plainBlackText ? Colors.black : Colors.white,
      fontSize: _dimensionFontSize,
      fontWeight: FontWeight.w600,
      fontFamily: _dimensionFontFamily,
    );
    final isDiameter = text.startsWith('⌀');
    final textSpan = isDiameter
        ? TextSpan(
            children: [
              TextSpan(text: '⌀', style: baseStyle.copyWith(fontSize: _dimensionFontSize * _diameterSymbolScale)),
              TextSpan(text: text.substring(1), style: baseStyle),
            ],
          )
        : TextSpan(text: text, style: baseStyle);
    final textPainter = TextPainter(text: textSpan, textDirection: TextDirection.ltr)..layout();
    const horizontalPadding = 4.0;
    const verticalPadding = 2.0;
    final chipRect = Rect.fromCenter(
      center: center,
      width: textPainter.width + horizontalPadding * 2,
      height: textPainter.height + verticalPadding * 2,
    );
    final chipRRect = RRect.fromRectAndRadius(chipRect, const Radius.circular(3));
    if (plainBlackText) {
      // On-device feedback: a numeric dimension (a measurement) no longer
      // gets a colored border at all - just the plain near-white chip, so
      // it reads unambiguously as a value rather than a status indicator.
      // Constraints (see _paintAxisIndicator/_paintTwoLineGlyph) keep the
      // solid-color-fill styling below instead, for exactly that "status
      // indicator" reading.
      canvas.drawRRect(chipRRect, Paint()..color = const Color(0xFFF5F5F5));
    } else {
      canvas.drawRRect(chipRRect, Paint()..color = color);
    }
    textPainter.paint(canvas, center - Offset(textPainter.width / 2, textPainter.height / 2));
  }

  /// Distance dimension: a standard two-extension-line-plus-offset-segment
  /// layout, offset perpendicular to the constrained points by a fixed
  /// pixel amount (so it reads clearly regardless of zoom), labeled with
  /// the constraint's own [DistanceConstraintDto.distance] (the solved
  /// value, not a measurement of the current screen geometry). Also handles
  /// an Ellipse axis constraint (see [SketchController.
  /// ellipseAxisForDistanceConstraint]) - technical-drawing-norms pass: an
  /// Ellipse has no uniform "radius", so each axis reads as an ordinary
  /// tip-to-tip length dimension here instead of [_paintRadiusDiameterDimension]'s
  /// radial leader, with the label doubled from the underlying (still
  /// centre-based, semi-axis) constraint value - the same "double for
  /// display" trick a Circle's diameter already uses.
  void _paintDistanceDimension(Canvas canvas, DistanceConstraintDto c, Color color, Offset labelOffset, {String? labelText}) {
    final ellipseAxis = controller.ellipseAxisForDistanceConstraint(c);
    final String pointAId;
    final String pointBId;
    final double displayValue;
    if (ellipseAxis != null) {
      (pointAId, pointBId) = ellipseAxis;
      displayValue = controller.ellipseAxisDisplayValue(c);
    } else {
      pointAId = c.pointAId;
      pointBId = c.pointBId;
      displayValue = c.distance;
    }
    final a = controller.points[pointAId];
    final b = controller.points[pointBId];
    if (a == null || b == null) return;
    final aScreen = transform.sketchToScreen(a.x, a.y);
    final bScreen = transform.sketchToScreen(b.x, b.y);

    final dimPaint = Paint()
      ..color = color
      ..strokeWidth = _dimensionStrokeWidth;

    // Bug-fix: this used to always lay out as a plain linear dimension (an
    // offset line parallel to a-b), even for horizontal/vertical
    // constraints - so a horizontal dimension between two points at
    // different heights rendered as a diagonal line indistinguishable from
    // a linear one once confirmed, even though the underlying constraint
    // correctly only pinned the X separation. Mirror [_layoutGhost]'s
    // vertical/horizontal layout here so the persisted rendering matches
    // the ghost preview the user placed.
    final Offset p1;
    final Offset p2;
    Offset? tangent;
    switch (c.orientation) {
      case 'vertical':
        const normal = Offset(1, 0);
        final offsetX = math.max(aScreen.dx, bScreen.dx) + _dimensionOffsetDistance(normal, labelOffset);
        p1 = Offset(offsetX, aScreen.dy);
        p2 = Offset(offsetX, bScreen.dy);
        // Bug fix (on-device feedback: "on a vertical dimension, up/down
        // swiping is reversed") - see [_dimensionLabelPlacement]'s own
        // `tangent` doc comment, and [_constraintLabelCenter]'s matching fix
        // (this function's own twin, which this must never drift from).
        tangent = const Offset(0, 1);
      case 'horizontal':
        const normal = Offset(0, 1);
        final offsetY = math.max(aScreen.dy, bScreen.dy) + _dimensionOffsetDistance(normal, labelOffset);
        p1 = Offset(aScreen.dx, offsetY);
        p2 = Offset(bScreen.dx, offsetY);
        // Same fix as `vertical` above, for left/right instead of up/down.
        tangent = const Offset(1, 0);
      default:
        final delta = bScreen - aScreen;
        if (delta.distance < 1e-6) return;
        final normal = _canonicalPerpendicular(delta);
        final offsetVec = normal * _dimensionOffsetDistance(normal, labelOffset);
        p1 = aScreen + offsetVec;
        p2 = bScreen + offsetVec;
    }

    _drawExtensionLine(canvas, aScreen, p1, dimPaint);
    _drawExtensionLine(canvas, bScreen, p2, dimPaint);
    canvas.drawLine(p1, p2, dimPaint);
    _drawDimensionArrows(canvas, p1, p2, color);

    // On-device feedback ("dimensions should be movable anywhere, leaders
    // and extension lines should work as expected"): the label can now
    // slide along the dimension line too, not just sit at its midpoint -
    // see [_dimensionLabelPlacement]'s own doc comment.
    final placement = _dimensionLabelPlacement(p1, p2, labelOffset, tangent: tangent);
    if (placement.leaderFrom != null) {
      canvas.drawLine(placement.leaderFrom!, placement.labelCenter, dimPaint);
    }
    _drawDimensionLabel(canvas, placement.labelCenter, labelText ?? dimensionValueText(displayValue), color, plainBlackText: true);
  }

  /// Radial (radius/diameter) dimension for a Circle or Arc's
  /// DistanceConstraint - see [SketchController.circleForDistanceConstraint]/
  /// [SketchController.arcForDistanceConstraint]/[SketchController.showsDiameterFor].
  /// On-device feedback: the leader now points wherever the label has been
  /// dragged (see [_radialDimensionGeometry]'s own doc comment), touching
  /// the boundary's actual geometry at that angle rather than the
  /// constraint's own fixed rim/start/end Point - "a better user experience
  /// shows the dimension actually pointing to the arc or circle". A radius
  /// dimension is a single leader from the touch point (arrowhead pointing
  /// back toward centre) out to a shoulder, then a horizontal landing leg
  /// to the label; a diameter dimension spans the whole circle (touch point
  /// through centre to the diametrically-opposite point), arrowheads at
  /// both ends, same shoulder/landing leg on the near side. For an Arc
  /// whose touch angle falls outside its own drawn sweep, a dashed grey
  /// extension fills the gap - see [_paintArcExtensionIfNeeded].
  void _paintRadiusDiameterDimension(
    Canvas canvas,
    DistanceConstraintDto c,
    Color color,
    Offset labelOffset,
    bool showsDiameter, {
    String? labelText,
  }) {
    final geometry = _radialDimensionGeometry(controller, transform, c, labelOffset);
    if (geometry == null) return;

    _paintArcExtensionIfNeeded(canvas, controller.arcForDistanceConstraint(c), c, geometry);

    final dimPaint = Paint()
      ..color = color
      ..strokeWidth = _dimensionStrokeWidth;
    final direction = Offset(math.cos(geometry.touchCanvasAngle), math.sin(geometry.touchCanvasAngle));

    if (showsDiameter) {
      canvas.drawLine(geometry.oppositeTouchScreen, geometry.touchScreen, dimPaint);
      canvas.drawLine(geometry.touchScreen, geometry.shoulderScreen, dimPaint);
      canvas.drawLine(geometry.shoulderScreen, geometry.labelCenter, dimPaint);
      _drawArrowhead(canvas, geometry.touchScreen, direction, color);
      _drawArrowhead(canvas, geometry.oppositeTouchScreen, -direction, color);
      _drawDimensionLabel(
        canvas,
        geometry.labelCenter,
        labelText ?? '⌀${dimensionValueText(c.distance * 2)}',
        color,
        plainBlackText: true,
      );
    } else {
      canvas.drawLine(geometry.touchScreen, geometry.shoulderScreen, dimPaint);
      canvas.drawLine(geometry.shoulderScreen, geometry.labelCenter, dimPaint);
      // On-device feedback: the arrowhead touches the boundary either way,
      // but must point *back towards the centre* (standard radius-dimension
      // convention - the leader reads as "this far, back to the centre")
      // rather than outward, which read as a disconnected mark instead of
      // a continuation of the centre-to-rim line.
      _drawArrowhead(canvas, geometry.touchScreen, -direction, color);
      _drawDimensionLabel(
        canvas,
        geometry.labelCenter,
        labelText ?? 'R${dimensionValueText(c.distance)}',
        color,
        plainBlackText: true,
      );
    }
  }

  /// Dashed grey (arc-extension) color - visually distinct from every real
  /// entity/dimension color so it reads unambiguously as "not really
  /// there", the same role [_referenceGhostColor] plays for a reference
  /// body's own ghost wireframe.
  static const Color _arcExtensionColor = Color(0xFF999999);

  /// On-device feedback: a radius/diameter leader is free to point anywhere
  /// around the full circle (dragging the label sweeps it continuously),
  /// but an Arc only actually draws part of that circle - if [geometry]'s
  /// touch angle falls in the "missing" part, this fills the gap with a
  /// dashed grey arc from whichever of [arc]'s two ends is angularly
  /// nearer (the shorter extension), so the arrowhead still visibly lands
  /// on something rather than floating in empty space. A full Circle (or
  /// any other shape - [arc] is null) draws nothing extra, since every
  /// angle is already real geometry.
  void _paintArcExtensionIfNeeded(
    Canvas canvas,
    SketchArcView? arc,
    DistanceConstraintDto c,
    RadialDimensionGeometry geometry,
  ) {
    if (arc == null) return;
    final center = controller.points[arc.centerPointId];
    final start = controller.points[arc.startPointId];
    final end = controller.points[arc.endPointId];
    if (center == null || start == null || end == null) return;
    final startAngle = normalizeSketchAngle(math.atan2(start.y - center.y, start.x - center.x));
    final endAngle = normalizeSketchAngle(math.atan2(end.y - center.y, end.x - center.x));
    // touchCanvasAngle is in Flutter's Y-down canvas convention; negate
    // back to the sketch's Y-up/CCW convention to compare against the
    // Arc's own sweep (see _arcScreenAngles' own doc comment on this same
    // negation).
    final touchSketchAngle = normalizeSketchAngle(-geometry.touchCanvasAngle);
    if (angleWithinArcSweep(touchSketchAngle, startAngle, endAngle)) return;

    final gapSize = normalizeSketchAngle(startAngle - endAngle);
    final distFromEnd = normalizeSketchAngle(touchSketchAngle - endAngle);
    final nearEnd = distFromEnd <= gapSize - distFromEnd;

    final touchSketchX = center.x + math.cos(touchSketchAngle) * c.distance;
    final touchSketchY = center.y + math.sin(touchSketchAngle) * c.distance;

    final (dashStartAngle, dashSweepAngle) = nearEnd
        ? _arcScreenAngles(center.x, center.y, end.x, end.y, touchSketchX, touchSketchY)
        : _arcScreenAngles(center.x, center.y, touchSketchX, touchSketchY, start.x, start.y);

    final rect = Rect.fromCircle(center: geometry.centerScreen, radius: geometry.radiusPixels);
    final dashPaint = Paint()
      ..color = _arcExtensionColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = _dimensionStrokeWidth;
    _drawDashedArc(canvas, rect, dashStartAngle, dashSweepAngle, dashPaint);
  }

  /// Line-to-line distance dimension (Stage 16 item 9's `LineDistanceConstraint`):
  /// same offset-segment layout as [_paintDistanceDimension], but with
  /// witness/extension lines running from each Line's own real endpoints
  /// (see the on-device feedback note below) rather than from two Points,
  /// since a `LineDistanceConstraint` references Lines directly and creates
  /// no Points of its own.
  ///
  /// Bug fix (on-device feedback: "this looks like the linear distance
  /// between midpoints" for what's supposed to be a perpendicular-distance
  /// dimension between two parallel Lines): it used to draw the dimension
  /// segment straight from Line 1's own midpoint to Line 2's own midpoint -
  /// only visually perpendicular when both Lines happen to have their
  /// midpoint at the same offset along their (shared, parallel) direction;
  /// any length mismatch between the two Lines put the two midpoints at
  /// different heights along that direction, drawing a visibly diagonal
  /// segment even though [c.distance] itself (the solver's own value) was
  /// always the correct perpendicular measurement. Now anchors at Line 1's
  /// midpoint and finds the foot of the perpendicular from there onto Line
  /// 2's own (infinite) line - exact, not an approximation, because
  /// `LineDistanceConstraint` is only ever offered for a parallel pair (see
  /// `canApplyConstraint`'s own gating), so the perpendicular to Line 1 is
  /// guaranteed perpendicular to Line 2 too, and the projection is
  /// independent of which point on Line 2 is used to find it.
  ///
  /// Bug fix (on-device feedback: "the leader lines should also originate
  /// from the ends of the lines, not the point - the dimension should feel
  /// line to line, not point to point"): the dimension segment itself
  /// (`p1`/`p2`, still anchored via the midpoint-based perpendicular
  /// projection above, so its length stays exactly [c.distance]) is
  /// unchanged, but each extension/leader line now starts from whichever
  /// of its own Line's two actual endpoints sits nearer the dimension
  /// segment, instead of from that Line's midpoint - a floating point with
  /// no relation to either Line's own geometry.
  void _paintLineDistanceDimension(Canvas canvas, LineDistanceConstraintDto c, Color color, Offset labelOffset, {String? labelText}) {
    final midA = _lineMidpointScreen(c.line1Id);
    final endpointsA = _lineEndpointsScreenFor(controller, transform, c.line1Id);
    final endpointsB = _lineEndpointsScreenFor(controller, transform, c.line2Id);
    if (midA == null || endpointsA == null || endpointsB == null) return;
    final dirA = endpointsA.$2 - endpointsA.$1;
    final lengthA = dirA.distance;
    if (lengthA < 1e-6) return;
    // `alongA` runs parallel to Line 1 itself; `perpToA` is the true
    // perpendicular, and (by construction below) also the direction the
    // dimension segment itself ends up running in - the two must not be
    // confused: the *offset* nudging the extension lines/label sideways
    // needs to run parallel to the Lines (`alongA`), same as every other
    // dimension type here, not along the dimension segment itself.
    final alongA = dirA / lengthA;
    final perpToA = Offset(-dirA.dy, dirA.dx) / lengthA;
    // Signed distance from midA to Line 2's own infinite line, measured
    // along `perpToA` - exact regardless of which of Line 2's two Points is
    // used here, since `perpToA` is perpendicular to Line 2's own direction
    // too (the parallel-pair precondition above).
    final toLineB = endpointsB.$1 - midA;
    final t = toLineB.dx * perpToA.dx + toLineB.dy * perpToA.dy;
    final midB = midA + perpToA * t;

    final delta = midB - midA;
    final length = delta.distance;
    if (length < 1e-6) return;
    final offset = alongA * _dimensionOffsetDistance(alongA, labelOffset);

    final dimPaint = Paint()
      ..color = color
      ..strokeWidth = _dimensionStrokeWidth;
    final p1 = midA + offset;
    final p2 = midB + offset;
    // On-device feedback ("the leader lines should originate from the ends
    // of the lines, not the mid point... to give the feeling the dimension
    // is line to line, not point to point"): the previous attempt here drew
    // *two* extension lines per Line (from both real endpoints, each offset
    // by the same along-the-Line vector) - since it's one absolute vector
    // added to both ends, whichever end is farther from the connector ends
    // up drawing a line that retraces the *entire* Line's own length before
    // reaching [p1]/[p2] (on-device feedback: "the extension lines cover
    // the sketch lines" / "originate from the wrong end" / "extend too far
    // beyond the dimension arrows"). Instead, draw exactly one extension
    // line per Line, from whichever real endpoint is nearest to that Line's
    // own connector point - always a real endpoint (per the original ask),
    // never overshoots past the arrows (it terminates exactly at [p1]/[p2],
    // the same point the arrows already anchor to), and always retraces the
    // *least* possible amount of the Line's own length. Mirrors the
    // 3D-embedded sketcher's own copy of this same painter/bug
    // (`sketch_constraint_overlay.dart`'s `_paintLineDistanceDimension`).
    //
    // On-device feedback, round 2 ("when the dimension is inside the lines,
    // an extension line is not required as the dimension arrows terminate
    // on the actual lines"): [p1]/[p2] always sit exactly on Line 1's/
    // Line 2's own infinite extension (each is that Line's own midpoint plus
    // a vector parallel to that Line - see [offset] above), so whenever the
    // connector point falls *within* that Line's own drawn segment (not past
    // either end), the arrow already terminates right on the sketch Line
    // itself - no witness line needed at all, only once the connector has
    // been dragged past one of the Line's own real ends. Mirrors the
    // 3D-embedded sketcher's own copy of this same painter/bug.
    final s1 = (p1 - endpointsA.$1).dx * alongA.dx + (p1 - endpointsA.$1).dy * alongA.dy;
    if (s1 < 0 || s1 > lengthA) {
      _drawExtensionLine(canvas, s1 < 0 ? endpointsA.$1 : endpointsA.$2, p1, dimPaint);
    }
    final dirB = endpointsB.$2 - endpointsB.$1;
    final lengthB = dirB.distance;
    if (lengthB > 1e-6) {
      final alongB = dirB / lengthB;
      final s2 = (p2 - endpointsB.$1).dx * alongB.dx + (p2 - endpointsB.$1).dy * alongB.dy;
      if (s2 < 0 || s2 > lengthB) {
        _drawExtensionLine(canvas, s2 < 0 ? endpointsB.$1 : endpointsB.$2, p2, dimPaint);
      }
    }
    canvas.drawLine(p1, p2, dimPaint);
    _drawDimensionArrows(canvas, p1, p2, color);

    // On-device feedback ("dimensions should be movable anywhere, leaders
    // and extension lines should work as expected") - see
    // [_dimensionLabelPlacement]'s own doc comment.
    final placement = _dimensionLabelPlacement(p1, p2, labelOffset);
    if (placement.leaderFrom != null) {
      canvas.drawLine(placement.leaderFrom!, placement.labelCenter, dimPaint);
    }
    _drawDimensionLabel(canvas, placement.labelCenter, labelText ?? dimensionValueText(c.distance), color, plainBlackText: true);
  }

  /// Vertical/Horizontal glyph: just a 'V'/'H' chip at the constrained
  /// Line's midpoint - there's no "value" to dimension, only the
  /// constraint's existence. On-device feedback: a constraint glyph (also
  /// used for Coincident's 'Coinc.' label) keeps the solid-color-fill
  /// styling (white text, no separate border needed since the fill itself
  /// carries the color) rather than [_drawDimensionLabel]'s numeric-
  /// dimension styling, so a bare relationship marker reads as a status
  /// indicator, distinct from an actual measured value.
  void _paintAxisIndicator(
    Canvas canvas,
    String pointAId,
    String pointBId,
    String label,
    Color color,
    Offset labelOffset,
  ) {
    final a = controller.points[pointAId];
    final b = controller.points[pointBId];
    if (a == null || b == null) return;
    final midpoint = _pairGlyphMidpoint(transform.sketchToScreen(a.x, a.y), transform.sketchToScreen(b.x, b.y));
    _drawDimensionLabel(canvas, midpoint + labelOffset, label, color);
  }

  /// Angle dimension: an ISO 129/ASME Y14.5-style arc between the two
  /// constrained Lines' own rays from their implied vertex - the two Lines
  /// need not share an endpoint, so the vertex is the intersection of their
  /// own infinite extensions ([_lineIntersectionScreen], the same
  /// intersection [_layoutGhost]'s own angle-ghost preview already
  /// computes), with witness (extension) lines out to the arc and tangent
  /// arrowheads at each end.
  ///
  /// Bug fix (on-device feedback: "dimensions should match technical
  /// drawing conventions" - this used to be a plain floating text chip, no
  /// arc/extension lines at all): [labelOffset] now determines the arc's
  /// own radius from the vertex (the full 2D vector, not just its
  /// horizontal component - mirrors [_radialDimensionGeometry]'s own "the
  /// entire drag is honoured" fix for the analogous "arbitrary direction,
  /// only distance-from-a-centre-point matters" problem) rather than just
  /// nudging a fixed floating chip. Falls back to the old plain-chip look
  /// for the same degenerate/near-parallel/implausibly-far-vertex cases
  /// [_layoutGhost]'s own angle preview already guards against.
  void _paintAngleDimension(Canvas canvas, AngleConstraintDto c, Color color, Offset labelOffset, {String? labelText}) {
    final text = labelText ?? '${dimensionValueText(c.angleDegrees, decimals: 1)}°';
    final midA = _lineMidpointScreen(c.line1Id);
    final midB = _lineMidpointScreen(c.line2Id);
    if (midA == null || midB == null) return;

    final endpointsA = _lineEndpointsScreenFor(controller, transform, c.line1Id);
    final endpointsB = _lineEndpointsScreenFor(controller, transform, c.line2Id);
    final intersection = endpointsA != null && endpointsB != null
        ? _lineIntersectionScreen(endpointsA.$1, endpointsA.$2, endpointsB.$1, endpointsB.$2)
        : null;
    final refDistance = (midB - midA).distance;
    final intersectionTooFar = intersection != null &&
        refDistance > 1e-6 &&
        ((intersection - midA).distance > refDistance * _maxAngleIntersectionRelativeDistance ||
            (intersection - midB).distance > refDistance * _maxAngleIntersectionRelativeDistance);

    if (intersection == null || intersectionTooFar) {
      final midpoint = (midA + midB) / 2;
      _drawDimensionLabel(canvas, midpoint + labelOffset, text, color, plainBlackText: true);
      return;
    }
    final directions = _angleScreenDirections(
      controller,
      transform,
      c.line1Id,
      c.line2Id,
      valueDegrees: c.angleDegrees,
      quadrant: c.quadrant,
    );
    if (directions == null) {
      final midpoint = (midA + midB) / 2;
      _drawDimensionLabel(canvas, midpoint + labelOffset, text, color, plainBlackText: true);
      return;
    }
    final (dir1, dir2) = directions;

    final bisector = dir1 + dir2;
    final bisectorDirection = bisector.distance < 1e-6 ? Offset(-dir1.dy, dir1.dx) : bisector / bisector.distance;
    final restingCenter = intersection + bisectorDirection * _angleGhostArcRadiusPixels + labelOffset;
    final radius = math.max((restingCenter - intersection).distance, _minDimensionOffsetMagnitude);

    final arcPoint1 = intersection + dir1 * radius;
    final arcPoint2 = intersection + dir2 * radius;

    final dimPaint = Paint()
      ..color = color
      ..strokeWidth = _dimensionStrokeWidth;
    // Paint() defaults to PaintingStyle.fill - drawArc with a fill-style
    // paint fills the pie wedge, not a stroked arc - the only call site in
    // this file that needs the style set explicitly.
    final arcPaint = Paint()
      ..color = color
      ..strokeWidth = _dimensionStrokeWidth
      ..style = PaintingStyle.stroke;

    // No extension line where the arrowhead already lands on the drawn segment: it would only cover the sketch line.
    Offset? extensionStart(Offset a, Offset b, Offset dir) {
      final da = (a - intersection).dx * dir.dx + (a - intersection).dy * dir.dy;
      final db = (b - intersection).dx * dir.dx + (b - intersection).dy * dir.dy;
      return switch (angleExtensionLineStart(da, db, radius)) { 0 => a, 1 => b, _ => null };
    }

    if (endpointsA != null) {
      final from = extensionStart(endpointsA.$1, endpointsA.$2, dir1);
      if (from != null) _drawExtensionLine(canvas, from, arcPoint1, dimPaint);
    }
    if (endpointsB != null) {
      final from = extensionStart(endpointsB.$1, endpointsB.$2, dir2);
      if (from != null) _drawExtensionLine(canvas, from, arcPoint2, dimPaint);
    }

    final startAngle = math.atan2(dir1.dy, dir1.dx);
    var sweep = math.atan2(dir2.dy, dir2.dx) - startAngle;
    if (sweep > math.pi) sweep -= 2 * math.pi;
    if (sweep <= -math.pi) sweep += 2 * math.pi;
    canvas.drawArc(Rect.fromCircle(center: intersection, radius: radius), startAngle, sweep, false, arcPaint);

    final sweepSign = sweep.isNegative ? -1.0 : 1.0;
    _drawArrowhead(canvas, arcPoint1, Offset(dir1.dy, -dir1.dx) * sweepSign, color);
    _drawArrowhead(canvas, arcPoint2, Offset(-dir2.dy, dir2.dx) * sweepSign, color);

    final placement = _angleLabelOnArc(intersection, dir1, dir2, restingCenter, radius);
    if (placement.leaderFrom != null) {
      canvas.drawLine(placement.leaderFrom!, placement.labelCenter, dimPaint);
    }
    _drawDimensionLabel(canvas, placement.labelCenter, text, color, plainBlackText: true);
  }

  /// Generic two-Line glyph (Stage 23e): a small text chip at the midpoint
  /// between each Line's own midpoint - the value-less counterpart to
  /// [_paintAngleDimension]'s anchor, used for Parallel/Perpendicular/
  /// EqualLength/Collinear, which only need to show their own existence.
  /// Solid-color-fill styling - see [_paintAxisIndicator]'s own doc comment.
  void _paintTwoLineGlyph(
    Canvas canvas,
    String line1Id,
    String line2Id,
    String label,
    Color color,
    Offset labelOffset,
  ) {
    final midpoint1 = _lineMidpointScreen(line1Id);
    final midpoint2 = _lineMidpointScreen(line2Id);
    if (midpoint1 == null || midpoint2 == null) return;
    final midpoint = (midpoint1 + midpoint2) / 2;
    _drawDimensionLabel(canvas, midpoint + labelOffset, label, color);
  }

  /// Point-to-Line distance dimension ([PointLineDistanceConstraintDto]):
  /// geometrically just a linear dimension between the Point and its own
  /// perpendicular foot on the Line's *infinite* extension (not clamped to
  /// the drawn segment - the constraint itself measures onto the infinite
  /// extension) - reuses [_paintDistanceDimension]'s own extension-line/
  /// arrowhead/leader layout exactly.
  ///
  /// Bug fix (on-device feedback: "dimensions should match technical
  /// drawing conventions" - this used to be a plain floating text chip, no
  /// extension lines at all).
  void _paintPointLineDistanceDimension(
    Canvas canvas,
    PointLineDistanceConstraintDto c,
    Color color,
    Offset labelOffset, {
    String? labelText,
  }) {
    final point = controller.points[c.pointId];
    final line = controller.lines[c.lineId];
    if (point == null || line == null) return;
    final lineStart = controller.points[line.startPointId];
    final lineEnd = controller.points[line.endPointId];
    if (lineStart == null || lineEnd == null) return;
    final pointScreen = transform.sketchToScreen(point.x, point.y);
    final lineStartScreen = transform.sketchToScreen(lineStart.x, lineStart.y);
    final lineEndScreen = transform.sketchToScreen(lineEnd.x, lineEnd.y);
    final lineDx = lineEndScreen.dx - lineStartScreen.dx;
    final lineDy = lineEndScreen.dy - lineStartScreen.dy;
    final lineLenSq = lineDx * lineDx + lineDy * lineDy;
    final Offset footScreen;
    if (lineLenSq < 1e-9) {
      footScreen = lineStartScreen;
    } else {
      final t = ((pointScreen.dx - lineStartScreen.dx) * lineDx + (pointScreen.dy - lineStartScreen.dy) * lineDy) /
          lineLenSq;
      footScreen = Offset(lineStartScreen.dx + t * lineDx, lineStartScreen.dy + t * lineDy);
    }

    final dimPaint = Paint()
      ..color = color
      ..strokeWidth = _dimensionStrokeWidth;

    final delta = footScreen - pointScreen;
    if (delta.distance < 1e-6) {
      _drawDimensionLabel(canvas, pointScreen + labelOffset, labelText ?? dimensionValueText(c.distance), color, plainBlackText: true);
      return;
    }
    final normal = _canonicalPerpendicular(delta);
    final offsetVec = normal * _dimensionOffsetDistance(normal, labelOffset);
    final p1 = pointScreen + offsetVec;
    final p2 = footScreen + offsetVec;

    _drawExtensionLine(canvas, pointScreen, p1, dimPaint);
    _drawExtensionLine(canvas, footScreen, p2, dimPaint);
    canvas.drawLine(p1, p2, dimPaint);
    _drawDimensionArrows(canvas, p1, p2, color);

    final placement = _dimensionLabelPlacement(p1, p2, labelOffset);
    if (placement.leaderFrom != null) {
      canvas.drawLine(placement.leaderFrom!, placement.labelCenter, dimPaint);
    }
    _drawDimensionLabel(canvas, placement.labelCenter, labelText ?? dimensionValueText(c.distance), color, plainBlackText: true);
  }

  Offset? _lineMidpointScreen(String lineId) {
    final line = controller.lines[lineId];
    if (line == null) return null;
    final start = controller.points[line.startPointId];
    final end = controller.points[line.endPointId];
    if (start == null || end == null) return null;
    return (transform.sketchToScreen(start.x, start.y) + transform.sketchToScreen(end.x, end.y)) / 2;
  }

  /// Fix #7 (Sketcher-roadmap feedback round): draws the same circumscribed
  /// + inscribed dashed guide circles the in-progress Polygon ghost shows
  /// (see the `PolygonGhost` case in [_paintActiveDrawGhost]) for every
  /// already-*placed* Polygon too, live off its current Point positions (so
  /// it tracks a drag, same as any other geometry), gated by the same
  /// [SketchController.createPolygonReferenceCircles] toggle - reads off
  /// [SketchController.polygons], the real persisted-entity map.
  ///
  /// Skips any Polygon that already has real
  /// [SketchPolygonView.circumscribedCircleId]/[SketchPolygonView.
  /// inscribedCircleId] Circles (see those fields' own doc comment) - those
  /// render through the ordinary Circle painter like any other Circle, so
  /// drawing this dashed overlay on top too would just double up on the
  /// exact same two circles.
  /// Reference-identity overhaul: marks every reference Point the backend flagged - a lost one (its corner is gone or ambiguous) with a red ring
  /// and a bang, a potentially-moved one (re-bound on weaker evidence) with an amber dashed ring - and the Point being re-attached with a pulse-free
  /// bold ring, so the problem is visible on the sketch itself and not only in the feature tree.
  void _paintFlaggedReferencePoints(Canvas canvas) {
    if (!controller.hasFlaggedReferences) return;
    final lost = controller.lostReferencePointIds;
    final moved = controller.movedReferencePointIds;
    final reattaching = controller.reattachPointId;
    for (final pointId in [...lost, ...moved]) {
      final point = controller.points[pointId];
      if (point == null) continue;
      final center = transform.sketchToScreen(point.x, point.y);
      final isLost = lost.contains(pointId);
      final color = isLost ? _lostReferenceColor : _movedReferenceColor;
      final ring = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = pointId == reattaching ? 3.5 : 2;
      if (isLost) {
        canvas.drawCircle(center, 11, ring);
        canvas.drawLine(center + const Offset(0, -5), center + const Offset(0, 1), ring..strokeWidth = 2);
        canvas.drawCircle(center + const Offset(0, 4.5), 1.2, Paint()..color = color);
      } else {
        const segments = 10;
        for (var i = 0; i < segments; i += 2) {
          final a0 = 2 * math.pi * i / segments;
          final a1 = 2 * math.pi * (i + 1) / segments;
          canvas.drawArc(Rect.fromCircle(center: center, radius: 11), a0, a1 - a0, false, ring);
        }
      }
    }
  }

  void _paintPolygonGuideCircles(Canvas canvas) {
    if (!controller.createPolygonReferenceCircles) return;
    final polygons = controller.polygons.values;
    if (polygons.isEmpty) return;
    final guidePaint = Paint()
      ..color = _constructionColor.withValues(alpha: 0.35)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final polygon in polygons) {
      if (polygon.circumscribedCircleId != null || polygon.inscribedCircleId != null) continue;
      final centerPoint = controller.points[polygon.centerPointId];
      if (centerPoint == null || polygon.vertexPointIds.length < 3) continue;
      final vertices = polygon.vertexPointIds.map((id) => controller.points[id]).toList();
      if (vertices.any((v) => v == null)) continue;
      final center = transform.sketchToScreen(centerPoint.x, centerPoint.y);
      final vertex0 = transform.sketchToScreen(vertices[0]!.x, vertices[0]!.y);
      final vertex1 = transform.sketchToScreen(vertices[1]!.x, vertices[1]!.y);
      final circumradiusPixels = (vertex0 - center).distance;
      _drawDashedCircle(canvas, center, circumradiusPixels, guidePaint);
      final firstEdgeMidpoint = Offset((vertex0.dx + vertex1.dx) / 2, (vertex0.dy + vertex1.dy) / 2);
      final inradiusPixels = (firstEdgeMidpoint - center).distance;
      _drawDashedCircle(canvas, center, inradiusPixels, guidePaint);
    }
  }

  /// Stage 13 item 5's ghost dimensions: every entry in
  /// [SketchController.ghosts], dashed and labeled '?' (or '⌀?' for a
  /// diameter ghost) regardless of the live geometric value - see
  /// [SketchController.currentGhostValue]'s doc comment for why the label
  /// itself never shows a number. The currently-tapped ghost (if any) is
  /// drawn in the active color; its sibling, if there is one, is dimmed.
  void _paintGhosts(Canvas canvas) {
    final ghost = controller.pendingDimensionGhost;
    if (ghost == null) return;
    final constraint = controller.ghostAsConstraint(ghost);
    if (constraint == null) return;
    // The preview is drawn by the very painters a confirmed dimension uses, at the placement the cursor gives it (or, once a click has
    // dropped it, where it was dropped), with a "?" for the value: what you see is what a click confirms.
    final color = ghost.key == controller.activeGhostKey ? _ghostActiveColor : _ghostPreviewColor;
    final offset = _placedLabelPixelOffset(controller, transform, constraint, controller.ghostPlacement(ghost));
    switch (constraint) {
      case DistanceConstraintDto c:
        if (controller.isRadiusDistanceConstraint(c) && (ghost.kind == GhostKind.radius || ghost.kind == GhostKind.diameter)) {
          _paintRadiusDiameterDimension(
            canvas,
            c,
            color,
            offset,
            ghost.kind == GhostKind.diameter,
            labelText: ghost.kind == GhostKind.diameter ? '⌀?' : 'R?',
          );
        } else {
          _paintDistanceDimension(canvas, c, color, offset, labelText: '?');
        }
      case PointLineDistanceConstraintDto c:
        _paintPointLineDistanceDimension(canvas, c, color, offset, labelText: '?');
      case LineDistanceConstraintDto c:
        _paintLineDistanceDimension(canvas, c, color, offset, labelText: '?');
      case AngleConstraintDto c:
        _paintAngleDimension(canvas, c, color, offset, labelText: '?');
      case final ConstraintDto c when isLaidOutDimension(c):
        _paintLaidOutDimension(canvas, c, color, offset, dimensionPreviewText(c));
      default:
        break;
    }
  }

  /// A part D dimension (bug report 2026-11-18): the sketch-unit layout of `dimension_types.dart` (the one the 3D view projects too),
  /// with its label moved [labelOffset] from its default place.
  void _paintLaidOutDimension(Canvas canvas, ConstraintDto constraint, Color color, Offset labelOffset, String text) {
    final layout = _laidOutDimensionForOffset(controller, transform, constraint, labelOffset);
    if (layout == null) return;
    Offset screen((double, double) p) => transform.sketchToScreen(p.$1, p.$2);
    final dimPaint = Paint()
      ..color = color
      ..strokeWidth = _dimensionStrokeWidth;
    for (final stroke in layout.strokes) {
      for (var i = 1; i < stroke.length; i++) {
        canvas.drawLine(screen(stroke[i - 1]), screen(stroke[i]), dimPaint);
      }
    }
    for (final (from, to) in layout.extensions) {
      _drawExtensionLine(canvas, screen(from), screen(to), dimPaint);
    }
    for (final (tip, from) in layout.arrows) {
      final d = screen(tip) - screen(from);
      if (d.distance < 1e-6) continue;
      _drawArrowhead(canvas, screen(tip), d / d.distance, color);
    }
    _drawDimensionLabel(canvas, screen(layout.label), text, color, plainBlackText: true);
  }

  /// Marks taps already picked under [LineConstructionMethod.midpoint] or
  /// [CircleConstructionMethod.threePoint] that aren't real Points yet -
  /// same deepOrange as the chain-start/circle-center "in progress"
  /// markers, since these are the same kind of transient construction aid.
  void _paintInProgressConstructionPicks(Canvas canvas) {
    final markerPaint = Paint()..color = Colors.deepOrange;
    final anchorX = controller.midpointAnchorX;
    final anchorY = controller.midpointAnchorY;
    if (anchorX != null && anchorY != null) {
      canvas.drawCircle(transform.sketchToScreen(anchorX, anchorY), 6, markerPaint);
    }
    for (final pick in controller.threePointCirclePicksSoFar) {
      canvas.drawCircle(transform.sketchToScreen(pick.$1, pick.$2), 6, markerPaint);
    }
  }

  /// New work package item 5's discoverability cue: a hollow green ring
  /// around whichever Line midpoint the cursor is currently snapped to (see
  /// [SketchController.hoveredLineMidpoint]) - otherwise a Line's midpoint
  /// is an invisible snap target until the moment it's actually tapped.
  void _paintMidpointSnapIndicator(Canvas canvas) {
    final midpoint = controller.hoveredLineMidpoint;
    if (midpoint == null) return;
    final screenPos = transform.sketchToScreen(midpoint.$1, midpoint.$2);
    canvas.drawCircle(
      screenPos,
      _midpointSnapIndicatorRadius,
      Paint()
        ..color = Colors.green
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  /// Stage 15 item 1: the dashed live preview of whatever the next tap
  /// would commit (see [SketchController.activeDrawGhost]) - drawn in the
  /// same in-progress deepOrange family as
  /// [_paintInProgressConstructionPicks]'s markers, since it's the same
  /// "not yet real" kind of feedback, just for the shape rather than a bare
  /// construction pick.
  static const Color _drawGhostColor = Colors.deepOrange;

  /// Stage 15 item 4's snap-candidate highlight color - cyan, distinct from
  /// every other highlight/marker color this painter already uses
  /// (purple selected, amber hover, green sketching cursor, deepOrange
  /// in-progress/ghost) and readable against both this painter's light
  /// background and a dark theme's canvas chrome around it.
  static const Color _snapCandidateColor = Colors.cyan;

  /// Session N (auto-constraint inference round): per-[LineInferenceKind]
  /// ghost/marker color. [LineInferenceKind.horizontal]/
  /// [LineInferenceKind.vertical] stay exactly `Colors.green` - the
  /// pre-existing Phase 6.1 cue this feature must not visually change -
  /// each newly added kind gets its own distinct color, chosen to stay
  /// clear of every color already in use elsewhere in this painter
  /// ([_drawGhostColor], [_snapCandidateColor], selected/hover colors),
  /// so a user can tell at a glance which relation is about to auto-apply.
  static const Map<LineInferenceKind, Color> _lineInferenceColors = {
    LineInferenceKind.horizontal: Colors.green,
    LineInferenceKind.vertical: Colors.green,
    LineInferenceKind.parallel: Colors.amber,
    LineInferenceKind.perpendicular: Colors.deepPurple,
    LineInferenceKind.tangent: Colors.pink,
    LineInferenceKind.pointOnCurve: Colors.teal,
    LineInferenceKind.collinear: Colors.amber,
  };

  /// Stage 15 item 4: highlights whichever existing Point (if any) the
  /// cursor is currently snapped onto while placing a new entity (see
  /// [SketchController.snapCandidatePointId]) - a filled circle at 2x a
  /// plain Point's render radius, plus a concentric ring outside it, so an
  /// otherwise-invisible "this tap will reuse that Point" outcome is
  /// visible before the tap happens.
  void _paintSnapCandidateHighlight(Canvas canvas) {
    final pointId = controller.snapCandidatePointId;
    if (pointId == null) return;
    final point = controller.points[pointId];
    if (point == null) return;
    final screenPos = transform.sketchToScreen(point.x, point.y);
    const highlightRadius = _snapHighlightPointRadius * 2;
    canvas.drawCircle(screenPos, highlightRadius, Paint()..color = _snapCandidateColor.withValues(alpha: 0.35));
    canvas.drawCircle(
      screenPos,
      highlightRadius + 3,
      Paint()
        ..color = _snapCandidateColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  /// Prompt B item B4: a brief highlight at the just-placed Point once it's
  /// been auto-linked to an existing Point by a CoincidentConstraint (see
  /// [SketchController.autoCoincidentIndicatorPointId]) - same cyan ring
  /// styling as [_paintSnapCandidateHighlight] (this sketcher's existing
  /// snap-feedback visual), reused here as instructed rather than inventing
  /// a new one. Cleared by the controller on the next tap.
  void _paintAutoCoincidentIndicator(Canvas canvas) {
    final pointId = controller.autoCoincidentIndicatorPointId;
    if (pointId == null) return;
    final point = controller.points[pointId];
    if (point == null) return;
    final screenPos = transform.sketchToScreen(point.x, point.y);
    const highlightRadius = _snapHighlightPointRadius * 2;
    canvas.drawCircle(screenPos, highlightRadius, Paint()..color = _snapCandidateColor.withValues(alpha: 0.35));
    canvas.drawCircle(
      screenPos,
      highlightRadius + 3,
      Paint()
        ..color = _snapCandidateColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  /// Point Merge: rings the Point that Merge will keep while it is offered (same cyan ring as the snap candidate), so the rule is never a surprise.
  void _paintMergeKeepRing(Canvas canvas) {
    final pointId = controller.mergeKeepPointId;
    if (pointId == null) return;
    final point = controller.points[pointId];
    if (point == null) return;
    final screenPos = transform.sketchToScreen(point.x, point.y);
    const highlightRadius = _snapHighlightPointRadius * 2;
    canvas.drawCircle(screenPos, highlightRadius, Paint()..color = _snapCandidateColor.withValues(alpha: 0.35));
    canvas.drawCircle(
      screenPos,
      highlightRadius + 3,
      Paint()
        ..color = _snapCandidateColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  /// Session N: the live glyph for whichever parallel/perpendicular/
  /// tangent/point-on-curve candidate (if any)
  /// [SketchController.activeLineInference] currently reports - a small
  /// colored ring at [LineInference.markerX]/[LineInference.markerY] (the
  /// exact tangent point, the nearest point on a curve, or an existing
  /// Line's midpoint - see that field's own doc comment), matching this
  /// painter's existing [_paintSnapCandidateHighlight]/
  /// [_paintAutoCoincidentIndicator] ring styling so every "this tap will
  /// auto-add a relation" cue in this sketcher reads as the same visual
  /// language, just recolored per kind (see [_lineInferenceColors]).
  /// Horizontal/Vertical candidates get no marker here - recoloring the
  /// ghost line itself (see [_paintActiveDrawGhost]'s [LineGhost] case) is
  /// the entire, unchanged pre-existing cue for those two.
  void _paintLineInferenceMarker(Canvas canvas) {
    final inference = controller.activeLineInference;
    if (inference == null) return;
    if (inference.kind == LineInferenceKind.horizontal || inference.kind == LineInferenceKind.vertical) return;
    final color = _lineInferenceColors[inference.kind]!;
    final screenPos = transform.sketchToScreen(inference.markerX, inference.markerY);
    const markerRadius = _snapHighlightPointRadius * 1.5;
    canvas.drawCircle(screenPos, markerRadius, Paint()..color = color.withValues(alpha: 0.35));
    canvas.drawCircle(
      screenPos,
      markerRadius + 3,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  /// The dashed alignment guides ([SketchController.activeAlignmentGuides]): thin dashed lines from the Points the cursor lines up
  /// with to where a tap would place the new point. In the same green as the horizontal/vertical snap; a snapping aid only.
  void _paintAlignmentGuides(Canvas canvas) {
    final guides = controller.activeAlignmentGuides;
    if (guides.isEmpty) return;
    final paint = Paint()
      ..color = _lineInferenceColors[LineInferenceKind.horizontal]!
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke;
    for (final guide in guides) {
      _drawDashedLine(
        canvas,
        transform.sketchToScreen(guide.fromX, guide.fromY),
        transform.sketchToScreen(guide.toX, guide.toY),
        paint,
      );
    }
  }

  void _paintActiveDrawGhost(Canvas canvas) {
    final ghost = controller.activeDrawGhost;
    if (ghost == null) return;
    final paint = Paint()
      ..color = _drawGhostColor
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    switch (ghost) {
      case LineGhost g:
        // Phase 6.1 (Session N: now [SketchController.activeLineInference],
        // the superset that also covers parallel/perpendicular/tangent/
        // point-on-curve - green for Horizontal/Vertical is unchanged, see
        // [_lineInferenceColors]) - signals the tap will auto-add a
        // constraint, colored by which one.
        final inference = controller.activeLineInference;
        final snapPaint = inference == null
            ? paint
            : (Paint()
              ..color = _lineInferenceColors[inference.kind]!
              ..strokeWidth = 1.5
              ..style = PaintingStyle.stroke);
        _drawDashedLine(
          canvas,
          transform.sketchToScreen(g.startX, g.startY),
          transform.sketchToScreen(g.endX, g.endY),
          snapPaint,
        );
      case CircleGhost g:
        final center = transform.sketchToScreen(g.centerX, g.centerY);
        final edge = transform.sketchToScreen(g.edgeX, g.edgeY);
        final radiusPixels = (edge - center).distance;
        _drawDashedCircle(canvas, center, radiusPixels, paint);
      case ArcGhost g:
        final center = transform.sketchToScreen(g.centerX, g.centerY);
        final start = transform.sketchToScreen(g.startX, g.startY);
        final radiusPixels = (start - center).distance;
        final rect = Rect.fromCircle(center: center, radius: radiusPixels);
        final (startAngle, sweepAngle) =
            _arcScreenAngles(g.centerX, g.centerY, g.startX, g.startY, g.endX, g.endY);
        _drawDashedArc(canvas, rect, startAngle, sweepAngle, paint);
      case RectGhost g:
        final corners = [g.corner0, g.corner1, g.corner2, g.corner3]
            .map((c) => transform.sketchToScreen(c.$1, c.$2))
            .toList();
        for (var i = 0; i < corners.length; i++) {
          _drawDashedLine(canvas, corners[i], corners[(i + 1) % corners.length], paint);
        }
      case PolygonGhost g:
        final vertices = g.vertices.map((v) => transform.sketchToScreen(v.$1, v.$2)).toList();
        for (var i = 0; i < vertices.length; i++) {
          _drawDashedLine(canvas, vertices[i], vertices[(i + 1) % vertices.length], paint);
        }
        if (g.showGuideCircles && vertices.length >= 3) {
          // Feedback round: the two circles every real regular polygon's
          // vertices/edge-midpoints always land on - a lighter guide paint
          // than the polygon outline itself so the two don't visually
          // compete, toggleable via [SketchController.togglePolygonGuideCircles].
          final guidePaint = Paint()
            ..color = paint.color.withValues(alpha: 0.35)
            ..style = PaintingStyle.stroke
            ..strokeWidth = paint.strokeWidth;
          final center = transform.sketchToScreen(g.centerX, g.centerY);
          final circumradiusPixels = (vertices[0] - center).distance;
          _drawDashedCircle(canvas, center, circumradiusPixels, guidePaint);
          final firstEdgeMidpoint = Offset(
            (vertices[0].dx + vertices[1].dx) / 2,
            (vertices[0].dy + vertices[1].dy) / 2,
          );
          final inradiusPixels = (firstEdgeMidpoint - center).distance;
          _drawDashedCircle(canvas, center, inradiusPixels, guidePaint);
        }
      case SlotGhost g:
        final center1 = transform.sketchToScreen(g.center1X, g.center1Y);
        final center2 = transform.sketchToScreen(g.center2X, g.center2Y);
        final a = transform.sketchToScreen(g.a.$1, g.a.$2);
        final b = transform.sketchToScreen(g.b.$1, g.b.$2);
        final c = transform.sketchToScreen(g.c.$1, g.c.$2);
        final d = transform.sketchToScreen(g.d.$1, g.d.$2);
        final radius1 = (a - center1).distance;
        final radius2 = (c - center2).distance;
        final (startAngle1, sweepAngle1) = _arcScreenAngles(g.center1X, g.center1Y, g.a.$1, g.a.$2, g.b.$1, g.b.$2);
        final (startAngle2, sweepAngle2) = _arcScreenAngles(g.center2X, g.center2Y, g.c.$1, g.c.$2, g.d.$1, g.d.$2);
        _drawDashedArc(
          canvas,
          Rect.fromCircle(center: center1, radius: radius1),
          startAngle1,
          sweepAngle1,
          paint,
        );
        _drawDashedLine(canvas, b, c, paint);
        _drawDashedArc(
          canvas,
          Rect.fromCircle(center: center2, radius: radius2),
          startAngle2,
          sweepAngle2,
          paint,
        );
        _drawDashedLine(canvas, d, a, paint);
      case EllipseGhost g:
        final center = transform.sketchToScreen(g.centerX, g.centerY);
        final major = transform.sketchToScreen(g.majorX, g.majorY);
        final majorRadiusPixels = (major - center).distance;
        final minorRadiusPixels = g.minorRadius * transform.pixelsPerUnit;
        final rotation = math.atan2(g.majorY - g.centerY, g.majorX - g.centerX);
        final ovalRect = Rect.fromCenter(
          center: Offset.zero,
          width: majorRadiusPixels * 2,
          height: minorRadiusPixels * 2,
        );
        canvas.save();
        canvas.translate(center.dx, center.dy);
        canvas.rotate(-rotation);
        _drawDashedOval(canvas, ovalRect, paint);
        canvas.restore();
      case EllipseArcGhost g:
        final center = transform.sketchToScreen(g.centerX, g.centerY);
        final major = transform.sketchToScreen(g.majorX, g.majorY);
        final majorRadiusPixels = (major - center).distance;
        final minorRadiusPixels = g.minorRadius * transform.pixelsPerUnit;
        final rotation = math.atan2(g.majorY - g.centerY, g.majorX - g.centerX);
        final ovalRect = Rect.fromCenter(
          center: Offset.zero,
          width: majorRadiusPixels * 2,
          height: minorRadiusPixels * 2,
        );
        // g.startAngle/g.endAngle are already the ellipse's own parametric
        // angles (see [EllipseArcGhost]'s own doc comment) - just the same
        // negate-for-screen-Y-flip [_arcScreenAngles]/
        // [_ellipseArcScreenAngles] apply, not a full re-derivation from
        // (x, y) positions.
        final sweep = normalizeSketchAngle(g.endAngle - g.startAngle);
        canvas.save();
        canvas.translate(center.dx, center.dy);
        canvas.rotate(-rotation);
        _drawDashedArc(canvas, ovalRect, -g.startAngle, -sweep, paint);
        canvas.restore();
      case SplineGhost g:
        // See SplineGhost's own doc comment / catmullRomPolyline's own doc
        // comment: a smooth approximation of the eventual curve, not the
        // real backend-computed one.
        final sketchPoints = [...g.throughPoints, g.cursor];
        final smoothed = catmullRomPolyline(sketchPoints);
        final screenPoints = [for (final p in smoothed) transform.sketchToScreen(p.$1, p.$2)];
        for (var i = 0; i < screenPoints.length - 1; i++) {
          _drawDashedLine(canvas, screenPoints[i], screenPoints[i + 1], paint);
        }
    }
  }

  /// On-device feedback round 2 ("in the offset tool, a ghost preview
  /// should be shown so the user knows which is positive and negative"):
  /// [SketchController.offsetPreviewGhosts]' own painter - always a
  /// [LineGhost]/[CircleGhost]/[ArcGhost] (see that getter's own doc
  /// comment for why), so this only needs those three of
  /// [_paintActiveDrawGhost]'s own cases, not the full switch. Same dashed
  /// [_drawGhostColor] styling - the two are mutually exclusive by mode
  /// ([SketchController.activeDrawGhost] is always null in
  /// [SketchMode.offset]), so there's no risk of the two reading as the
  /// same kind of feedback when they're actually showing different things.
  void _paintOffsetPreviewGhosts(Canvas canvas) {
    final paint = Paint()
      ..color = _drawGhostColor
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    _paintLineCircleArcGhosts(canvas, controller.offsetPreviewGhosts, paint);
  }

  /// Sketcher-roadmap Phase 7 (2D Pattern/Mirror): [SketchController.
  /// patternMirrorGhosts]' own painter - shares [_paintOffsetPreviewGhosts]'
  /// exact Line/Circle/Arc-only rendering (both getters only ever produce
  /// those three ghost kinds) via [_paintLineCircleArcGhosts]. Unlike Offset
  /// (mode-exclusive with [SketchController.activeDrawGhost]), this paints
  /// in every mode - it also covers already-committed instances, not just a
  /// live in-progress one - so it's called unconditionally, not gated on
  /// [SketchMode.pattern].
  ///
  /// Bug fix (on-device feedback: "patterned curves/lines are still not
  /// selectable, dynamic highlight isn't working"): every committed
  /// instance's own derived copies used to paint in this one flat
  /// [_drawGhostColor], with no hover/selected styling at all - unlike
  /// every real Line/Circle/Arc's own paint loop below, which already
  /// checks both. A hovered or selected instance's own copies are now
  /// redrawn on top in [_hoverColor]/[_selectedColor] (selected wins if
  /// somehow both - can't actually happen, since a fresh hover always
  /// clears once something is tapped-selected), the same emphasis colors
  /// and [_lineStrokeWidthEmphasis] every other entity kind already uses -
  /// see [SketchController.patternMirrorGhostsForInstance]'s own doc
  /// comment for why this needs a second, id-keyed query rather than just
  /// filtering [patternMirrorGhosts] itself (that flat list carries no id).
  void _paintPatternMirrorGhosts(Canvas canvas) {
    final paint = Paint()
      ..color = _drawGhostColor
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    _paintLineCircleArcGhosts(canvas, controller.patternMirrorGhosts, paint);

    final hovered = controller.hoveredEntity(transform.pixelsPerUnit);
    final hoveredInstanceId = (hovered != null &&
            (hovered.kind == SelectionKind.patternInstance || hovered.kind == SelectionKind.mirrorInstance))
        ? hovered.id
        : null;
    final selectedInstanceIds = {
      for (final s in controller.selectionSet)
        if (s.kind == SelectionKind.patternInstance || s.kind == SelectionKind.mirrorInstance) s.id,
    };
    final highlightInstanceIds = {if (hoveredInstanceId != null) hoveredInstanceId, ...selectedInstanceIds};
    for (final instanceId in highlightInstanceIds) {
      final highlightPaint = Paint()
        ..color = selectedInstanceIds.contains(instanceId) ? _selectedColor : _hoverColor
        ..strokeWidth = _lineStrokeWidthEmphasis
        ..style = PaintingStyle.stroke;
      _paintLineCircleArcGhosts(canvas, controller.patternMirrorGhostsForInstance(instanceId), highlightPaint);
    }
  }

  void _paintLineCircleArcGhosts(Canvas canvas, List<DrawGhost> ghosts, Paint paint) {
    for (final ghost in ghosts) {
      switch (ghost) {
        case LineGhost g:
          _drawDashedLine(
            canvas,
            transform.sketchToScreen(g.startX, g.startY),
            transform.sketchToScreen(g.endX, g.endY),
            paint,
          );
        case CircleGhost g:
          final center = transform.sketchToScreen(g.centerX, g.centerY);
          final edge = transform.sketchToScreen(g.edgeX, g.edgeY);
          _drawDashedCircle(canvas, center, (edge - center).distance, paint);
        case ArcGhost g:
          final center = transform.sketchToScreen(g.centerX, g.centerY);
          final start = transform.sketchToScreen(g.startX, g.startY);
          final radiusPixels = (start - center).distance;
          final rect = Rect.fromCircle(center: center, radius: radiusPixels);
          final (startAngle, sweepAngle) =
              _arcScreenAngles(g.centerX, g.centerY, g.startX, g.startY, g.endX, g.endY);
          _drawDashedArc(canvas, rect, startAngle, sweepAngle, paint);
        default:
          break;
      }
    }
  }

  /// On-device feedback: fills the closed loop(s) formed by
  /// [referenceGhostSegments] (the existing Body's real edges, projected
  /// onto this Sketch's plane) with a soft tint - "shade the area enclosed
  /// by the lines projected onto the canvas" was the original ask when the
  /// perspective 3D backdrop was removed, but only [_paintClosedProfileFill]
  /// (the Sketch's own drawn geometry) ever got wired up; the projected
  /// ghost outline itself stayed unfilled.
  ///
  /// [referenceGhostSegments] carries no id/topology of its own (unlike
  /// [SketchController.closedProfileFills], which the backend's own
  /// `detect_profile` already resolved into real outer/inner loops) - just
  /// a flat, unordered bag of (start, end) coordinate pairs from every
  /// visible Body's mesh edges merged together (see [PartScreen._openSketch]).
  /// [closedGhostLoops] does its own light graph pass to recover which of
  /// them form real closed loops - see its own doc comment for exactly how
  /// and why this is deliberately a v1 (no nested-hole punch-out).
  void _paintReferenceGhostFill(Canvas canvas) {
    if (referenceBodyHidden || referenceGhostSegments.isEmpty) return;
    final loops = closedGhostLoops(referenceGhostSegments);
    if (loops.isEmpty) return;
    final fillPaint = Paint()..color = _referenceGhostColor.withValues(alpha: 0.12);
    for (final loop in loops) {
      final path = Path();
      final first = transform.sketchToScreen(loop.first.$1, loop.first.$2);
      path.moveTo(first.dx, first.dy);
      for (final point in loop.skip(1)) {
        final screen = transform.sketchToScreen(point.$1, point.$2);
        path.lineTo(screen.dx, screen.dy);
      }
      path.close();
      canvas.drawPath(path, fillPaint);
    }
  }

  /// A soft green fill over every one of the Sketch's closed profile loops
  /// (if any), so a profile that's ready to Extrude reads as a "solid"
  /// before the user even opens the context menu.
  /// [SketchController.closedProfileFills] is empty whenever there's no
  /// usable profile at all, so this is a no-op for every sketch that
  /// doesn't have one.
  ///
  /// Bug fix: this used to only ever handle a single loop with no holes
  /// (`controller.closedProfilePointIds`, a plain `List<String>?`), so a
  /// sketch with a MultiProfile (C2, 2+ disjoint outer loops) or a hole
  /// (C1) never got any area filled at all. Now every outer loop in
  /// [SketchController.closedProfileFills] is filled independently, each
  /// with its own holes (`ProfileLoopDto.innerLoops`) punched out via an
  /// even-odd sub-path - the same convention `Path.combine` and most 2D
  /// vector tools use for "outer boundary plus holes".
  void _paintClosedProfileFill(Canvas canvas) {
    for (final loop in controller.closedProfileFills) {
      final path = _profileLoopPath(loop);
      if (path == null) continue;
      canvas.drawPath(path, Paint()..color = const Color(0xFF4CAF82).withValues(alpha: 0.15));
      canvas.drawPath(
        path,
        Paint()
          ..color = const Color(0xFF4CAF82).withValues(alpha: 0.35)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
  }

  /// Bug fix (on-device feedback: a visually-closed shape wasn't picked up
  /// as a profile, with no clue why): draws a dashed red ring around every
  /// Point in [SketchController.profileBranchPointIds] - a real T-junction
  /// (3+ non-construction Lines/Arcs/Splines meeting at one Point) the
  /// backend's closed-loop detection correctly excludes from a simple
  /// cycle, most often created by an auto-Coincident drag-snap landing on
  /// an existing joint instead of a chain's one true open end. Makes the
  /// "why doesn't this close" question answerable by just looking at the
  /// canvas instead of reading the Extrude error text.
  void _paintProfileBranchPoints(Canvas canvas) {
    if (controller.profileBranchPointIds.isEmpty) return;
    final paint = Paint()
      ..color = _overConstrainedColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    for (final pointId in controller.profileBranchPointIds) {
      final point = controller.points[pointId];
      if (point == null) continue;
      _drawDashedCircle(canvas, transform.sketchToScreen(point.x, point.y), 10, paint);
    }
  }

  /// One outer [loop]'s fill path, with a hole punched out for each of its
  /// `innerLoops` via [PathFillType.evenOdd] - returns null if the loop's
  /// own boundary can't be built (see [_addLoopBoundary]). A hole that
  /// can't be built is simply skipped (still shows the outer fill, just
  /// without that one hole) rather than voiding the whole loop's fill.
  Path? _profileLoopPath(ProfileLoopDto loop) {
    final path = Path()..fillType = PathFillType.evenOdd;
    if (!_addLoopBoundary(path, loop)) return null;
    for (final inner in loop.innerLoops) {
      _addLoopBoundary(path, inner);
    }
    return path;
  }

  /// Adds [loop]'s boundary to [path] as a closed sub-path, and reports
  /// whether it could: false if any of the loop's own Points are missing
  /// from [SketchController.points] (a stale/in-flight profile response
  /// racing a local edit).
  ///
  /// Bug fix: a standalone Circle profile is reported as exactly 2 Points
  /// (center, radius point - see `app.sketch.profile._circle_profile`),
  /// not an ordered polygon boundary - treating those 2 points as a
  /// (degenerate, invisible) 2-point polygon silently drew nothing for
  /// every Circle profile, both as an outer loop and as a hole. The same
  /// 2-vs-3+ point count `SketchController._refreshProfile`'s filter uses
  /// tells the two cases apart here: a real polygon loop always has 3+
  /// points, so an exact 2 is unambiguously a Circle - unless it's
  /// actually an Ellipse profile (also reported as exactly 2 Points,
  /// center + major-axis - see `app.sketch.profile._ellipse_profile`),
  /// checked first via [loop]'s own entity id so a plain circular fill
  /// isn't drawn in place of the real (possibly non-circular, rotated)
  /// ellipse shape.
  ///
  /// Bug fix (on-device feedback: closed-profile detection either didn't
  /// pick up Text at all, or read as wrong): a Text-contour loop
  /// (`loop.pointIds` empty, `line_ids` holding just the owning Text
  /// entity's id - see `app.sketch.profile._text_profile`) used to have no
  /// packed-point convention this function recognized at all, so it always
  /// returned false here - no green "ready to extrude" overlay was ever
  /// drawn for a Text profile, even a genuinely closed one, which read as
  /// "profile detection doesn't see my text." Text's own tessellated
  /// polygon travels separately, in `loop.textVertices`/`ProfileLoopDto.
  /// isTextLoop` (`ProfileResponse.text_vertices`, added alongside this
  /// fix - previously computed server-side by `_text_profile` but never
  /// round-tripped to the client at all), already placed in sketch-local
  /// (x, y) the same way every other entity's `pointIds` resolve to
  /// screen space below - so it's added as a closed sub-path directly,
  /// exactly like the ordinary polygon case just past this branch. A
  /// glyph's own holes (e.g. "o"'s counter) are separate `innerLoops`
  /// entries, each itself a Text loop with its own `textVertices` -
  /// [_profileLoopPath] already adds every `innerLoops` entry as its own
  /// sub-path into the same even-odd [path], so a hole "just works" here
  /// with no extra handling.
  bool _addLoopBoundary(Path path, ProfileLoopDto loop) {
    if (loop.isTextLoop) {
      final vertices = loop.textVertices!;
      if (vertices.length < 3) return false;
      final screenPoints = [for (final v in vertices) transform.sketchToScreen(v.$1, v.$2)];
      path.addPolygon(screenPoints, true);
      return true;
    }

    // On-device feedback fix: a Profile loop can now reference a Pattern/
    // Mirror instance's own derived (synthetic-id) Points/Arcs, not just
    // real ones - `controller.points`/`controller.arcs` only ever hold the
    // real geometry, so every lookup below falls back to
    // [SketchController.committedPatternMirrorExpansion] (recomputed fresh
    // here, cheap: nothing under a few dozen entities in practice, and this
    // whole painter already re-runs every frame off [controller]'s own
    // [AnimatedBuilder]).
    final expansion = controller.committedPatternMirrorExpansion;
    (double, double)? pointXY(String id) {
      final real = controller.points[id];
      if (real != null) return (real.x, real.y);
      return expansion.points[id];
    }

    final points = <Offset>[];
    for (final id in loop.pointIds) {
      final xy = pointXY(id);
      if (xy == null) return false;
      points.add(transform.sketchToScreen(xy.$1, xy.$2));
    }

    final ellipseId = loop.lineIds.length == 1 ? loop.lineIds[0] : null;
    final ellipse = ellipseId == null ? null : controller.ellipses[ellipseId];
    if (ellipse != null && points.length == 2) {
      final center = points[0];
      final major = points[1];
      final majorRadiusPixels = (major - center).distance;
      final centerPoint = controller.points[ellipse.centerPointId]!;
      final minorPoint = controller.points[ellipse.minorPointId]!;
      final minorRadiusPixels = (transform.sketchToScreen(minorPoint.x, minorPoint.y) -
              transform.sketchToScreen(centerPoint.x, centerPoint.y))
          .distance;
      final rotation = math.atan2(
        controller.points[ellipse.majorPointId]!.y - centerPoint.y,
        controller.points[ellipse.majorPointId]!.x - centerPoint.x,
      );
      final ovalPath = Path()
        ..addOval(Rect.fromCenter(center: Offset.zero, width: majorRadiusPixels * 2, height: minorRadiusPixels * 2));
      final matrix = Matrix4.translationValues(center.dx, center.dy, 0)..rotateZ(-rotation);
      path.addPath(ovalPath, Offset.zero, matrix4: matrix.storage);
      return true;
    }

    // Pattern/Mirror only ever produces Line/Circle/Arc copies (never a
    // Spline - see `pattern_mirror_expansion.dart`'s `PatternMirrorEntityKind`),
    // so only the Arc lookups below need a synthetic-id fallback.
    final syntheticArcs = <String, PatternMirrorExpandedEntity>{
      for (final entity in expansion.entities)
        if (entity.kind == PatternMirrorEntityKind.arc) entity.id: entity,
    };
    final hasArc = loop.lineIds.any((id) => controller.arcs.containsKey(id) || syntheticArcs.containsKey(id));
    final hasSpline = loop.lineIds.any((id) => controller.splines.containsKey(id));
    if (!hasArc && !hasSpline) {
      if (points.length == 2) {
        final center = points[0];
        final radius = (points[1] - center).distance;
        path.addOval(Rect.fromCircle(center: center, radius: radius));
        return true;
      }
      if (points.length < 3) return false;
      path.addPolygon(points, true);
      return true;
    }

    // A Line/Arc/Spline-mixed loop (e.g. a rounded-corner rectangle, or a
    // loop with one curved edge) - at least 2 points (two Arcs alone can
    // close a full circle), each hop built as its own straight or curved
    // segment rather than blindly polygon-connecting every point, mirroring
    // app.document.extrude.wire_for_profile's identical straight-vs-curved-
    // per-hop distinction on the backend. A Spline hop's own interior
    // through-points never appear in [loop.pointIds] (only its first/last -
    // same packed convention as an Arc's or Ellipse's endpoints), so its
    // full segment list is walked from the SketchSplineView itself, in
    // through-point order or reversed to match whichever end
    // [loop.pointIds] visits first.
    if (points.length < 2) return false;
    path.moveTo(points[0].dx, points[0].dy);
    final n = points.length;
    for (var i = 0; i < n; i++) {
      final next = points[(i + 1) % n];
      final entityId = i < loop.lineIds.length ? loop.lineIds[i] : null;
      final spline = entityId == null ? null : controller.splines[entityId];
      if (spline != null) {
        var segments = spline.segments();
        if (loop.pointIds[i] == spline.throughPointIds.last) {
          segments = [for (final s in segments.reversed) (s.$4, s.$3, s.$2, s.$1)];
        }
        for (final segment in segments) {
          final c1 = controller.points[segment.$2];
          final c2 = controller.points[segment.$3];
          final end = controller.points[segment.$4];
          if (c1 == null || c2 == null || end == null) return false;
          final c1Screen = transform.sketchToScreen(c1.x, c1.y);
          final c2Screen = transform.sketchToScreen(c2.x, c2.y);
          final endScreen = transform.sketchToScreen(end.x, end.y);
          path.cubicTo(c1Screen.dx, c1Screen.dy, c2Screen.dx, c2Screen.dy, endScreen.dx, endScreen.dy);
        }
        continue;
      }
      final arc = entityId == null ? null : controller.arcs[entityId];
      final syntheticArc = arc == null && entityId != null ? syntheticArcs[entityId] : null;
      final arcCenterId = arc?.centerPointId ?? syntheticArc?.centerPointId;
      final arcStartId = arc?.startPointId ?? syntheticArc?.startPointId;
      final arcEndId = arc?.endPointId ?? syntheticArc?.endPointId;
      final arcCenter = arcCenterId == null ? null : pointXY(arcCenterId);
      final arcStart = arcStartId == null ? null : pointXY(arcStartId);
      final arcEnd = arcEndId == null ? null : pointXY(arcEndId);
      if (arc == null && syntheticArc == null) {
        path.lineTo(next.dx, next.dy);
        continue;
      }
      if (arcCenter == null || arcStart == null || arcEnd == null) {
        path.lineTo(next.dx, next.dy);
        continue;
      }
      final centerScreen = transform.sketchToScreen(arcCenter.$1, arcCenter.$2);
      final radiusPixels = (transform.sketchToScreen(arcStart.$1, arcStart.$2) - centerScreen).distance;
      final rect = Rect.fromCircle(center: centerScreen, radius: radiusPixels);
      final (startAngle, sweepAngle) = _arcScreenAngles(
        arcCenter.$1,
        arcCenter.$2,
        arcStart.$1,
        arcStart.$2,
        arcEnd.$1,
        arcEnd.$2,
      );
      // loop.pointIds[i] may be the Arc's own start or end Point,
      // depending on which direction profile.py's graph walk traced this
      // loop in - trace the identical physical arc backward (from the end
      // angle, by the negative sweep) when it's the latter, so the fill
      // always follows the real curve regardless of trace direction (same
      // resolution as extrude.py's wire_for_profile).
      if (loop.pointIds[i] == arcStartId) {
        path.arcTo(rect, startAngle, sweepAngle, false);
      } else {
        path.arcTo(rect, startAngle + sweepAngle, -sweepAngle, false);
      }
    }
    path.close();
    return true;
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = canvasColor.withValues(alpha: canvasOpacity));

    _paintReferenceGhostFill(canvas);

    if (!referenceBodyHidden && referenceGhostSegments.isNotEmpty) {
      final ghostPaint = Paint()
        ..color = _referenceGhostColor
        ..strokeWidth = 1;
      for (final segment in referenceGhostSegments) {
        final start = transform.sketchToScreen(segment.$1.$1, segment.$1.$2);
        final end = transform.sketchToScreen(segment.$2.$1, segment.$2.$2);
        _drawDashedLine(canvas, start, end, ghostPaint);
      }
    }

    // Sketcher-roadmap Phase 4.3 v1: the reference body's own pick targets
    // for body-vertex dimensioning (see SketchController.
    // pickReferenceGhostVertex) - small, solid dots (distinct from the
    // dashed wireframe above) so they read as tappable rather than just
    // more outline. Only in SketchMode.dimension/convert - a select-mode/
    // draw-mode canvas has nothing to do with them, and drawing them
    // unconditionally would just be visual clutter on every other body
    // corner. Convert Entities' own staged-but-not-yet-converted picks
    // (SketchController.pendingConvertVertices) paint in [_selectedColor]
    // instead, the same purple every other "picked" highlight in this
    // painter already uses, so a staged vertex reads as selected rather
    // than just another tappable ghost before its own Tick actually
    // converts it.
    //
    // Reference-identity overhaul: also shown (smaller) while a select / draw
    // tool is active, since aiming at one of these corners now snaps to / picks
    // it with no Convert mode (see SketchCanvas._dispatchTap) - and the one
    // under the cursor is ringed so the user can see what a tap will use.
    // While re-attaching a lost reference they are the picks, and the corners
    // the backend says it might have been (an ambiguous match) are amber.
    final dimensionOrConvert = controller.mode == SketchMode.dimension || controller.mode == SketchMode.convert;
    final implicitReference = controller.mode == SketchMode.select || controller.mode == SketchMode.draw;
    if (!referenceBodyHidden &&
        referenceGhostVertices.isNotEmpty &&
        (dimensionOrConvert || implicitReference || controller.isReattaching)) {
      final pendingVertices =
          controller.mode == SketchMode.convert ? controller.pendingConvertVertices : const <(String, int)>[];
      final candidates = controller.reattachCandidates;
      final cursorScreen = transform.sketchToScreen(controller.cursorX, controller.cursorY);
      for (final (bodyId, vertexIndex, x, y) in referenceGhostVertices) {
        final isPending = pendingVertices.any((p) => p.$1 == bodyId && p.$2 == vertexIndex);
        final isCandidate = candidates.contains((bodyId, vertexIndex));
        final screen = transform.sketchToScreen(x, y);
        final aimed = (screen - cursorScreen).distance <= _ghostHitRadiusPixels;
        final vertexPaint = Paint()
          ..color = isPending
              ? _selectedColor
              : isCandidate
                  ? _lostReferenceColor
                  : _referenceGhostColor;
        final baseRadius = (dimensionOrConvert || controller.isReattaching) ? 3.5 : 2.5;
        canvas.drawCircle(screen, isPending ? 5 : (isCandidate ? 5.5 : baseRadius), vertexPaint);
        if (aimed && !dimensionOrConvert) {
          canvas.drawCircle(
            screen,
            8,
            Paint()
              ..color = _snapCandidateColor
              ..style = PaintingStyle.stroke
              ..strokeWidth = 2,
          );
        }
      }
    }

    // Convert Entities' own staged edge picks - a solid highlighted
    // overlay on top of the dashed reference wireframe (drawn above),
    // mirroring the vertex dots' own pending/not-pending distinction.
    if (!referenceBodyHidden && controller.mode == SketchMode.convert && controller.pendingConvertEdges.isNotEmpty) {
      final pendingEdges = controller.pendingConvertEdges;
      final pendingEdgePaint = Paint()
        ..color = _selectedColor
        ..strokeWidth = 2.5;
      for (final (bodyId, edgeIndex, start, end) in referenceGhostEdges) {
        if (!pendingEdges.any((p) => p.$1 == bodyId && p.$2 == edgeIndex)) continue;
        canvas.drawLine(
          transform.sketchToScreen(start.$1, start.$2),
          transform.sketchToScreen(end.$1, end.$2),
          pendingEdgePaint,
        );
      }
    }

    _paintClosedProfileFill(canvas);
    _paintProfileBranchPoints(canvas);

    final hovered = controller.hoveredEntity(transform.pixelsPerUnit);
    final selectionSet = controller.selectionSet;
    // On-device feedback (bug fix): this used to only check [selectionSet]
    // (SketchMode.select's own multi-selection), so an entity picked into
    // [SketchController.dimensionSelection] while in SketchMode.dimension
    // rendered with no highlight at all - only the dimension bar's own chip
    // list showed what was picked. The two lists are never populated at the
    // same time (different modes), so checking both here is safe.
    //
    // On-device feedback: selecting a Constraint (SelectionKind.constraint)
    // used to highlight nothing at all - the Line/Point it actually drives
    // gave no visual feedback. Expand every selected Constraint into the
    // Line/Point ids it references up front, then fold that into
    // [isSelected] below (and into the Circle/Arc loops further down, which
    // key off their defining Points rather than off `isSelected` directly).
    final constraintReferencedPointIds = <String>{};
    final constraintReferencedLineIds = <String>{};
    for (final selection in selectionSet) {
      if (selection.kind != SelectionKind.constraint) continue;
      final refs = controller.entitiesReferencedByConstraint(selection.id);
      constraintReferencedPointIds.addAll(refs.pointIds);
      constraintReferencedLineIds.addAll(refs.lineIds);
    }
    bool isSelected(SelectionKind kind, String id) =>
        selectionSet.any((s) => s.kind == kind && s.id == id) ||
        controller.dimensionSelection.any((s) => s.kind == kind && s.id == id) ||
        (kind == SelectionKind.line && constraintReferencedLineIds.contains(id)) ||
        (kind == SelectionKind.point && constraintReferencedPointIds.contains(id));

    _paintWorldAxisLines(canvas, size, hovered, isSelected);

    final referencePaint = Paint()
      ..color = referenceHelperColor
      ..strokeWidth = _lineStrokeWidth * 0.8
      ..style = PaintingStyle.stroke;
    for (final line in controller.lines.values) {
      if (controller.isWorldAxisLine(line.id)) continue; // drawn infinite by [_paintWorldAxisLines]
      final start = controller.points[line.startPointId];
      final end = controller.points[line.endPointId];
      if (start == null || end == null) continue;
      if (controller.isReferenceHelper(line.id)) {
        canvas.drawLine(transform.sketchToScreen(start.x, start.y), transform.sketchToScreen(end.x, end.y), referencePaint);
        continue;
      }
      final lineIsGrabbed = controller.draggingLineId == line.id;
      final lineIsSelected = isSelected(SelectionKind.line, line.id);
      final isHovered = hovered?.kind == SelectionKind.line && hovered!.id == line.id;
      // Per-entity colours come from the backend: green when the last solve converged and none of the entity's defining Points
      // is in its free set (SketchController.isEntityFullyConstrained); red from the two backend-derived sources
      // (backendFlaggedOverConstrainedPointIds/degenerateConstraintPointIds). Over-constrained takes
      // priority over construction (a warning that matters regardless of
      // whether the Line is construction geometry), fully-constrained does
      // not (construction's own color stays the stronger signal there).
      final lineIsOverConstrained = controller.isPointForcedOverConstrained(line.startPointId) ||
          controller.isPointForcedOverConstrained(line.endPointId);
      final lineIsFullyConstrained = controller.isEntityFullyConstrained([line.startPointId, line.endPointId]);
      final linePaint = Paint()
        ..color = lineIsGrabbed
            ? _grabbedColor
            : lineIsSelected
                ? _selectedColor
                : isHovered
                    ? _hoverColor
                    : lineIsOverConstrained
                        ? _overConstrainedColor
                        : line.construction
                            ? _constructionColor
                            : lineIsFullyConstrained
                                ? _fullyConstrainedColor
                                : _unconstrainedColor
        ..strokeWidth = lineIsGrabbed || lineIsSelected || isHovered ? _lineStrokeWidthEmphasis : _lineStrokeWidth;
      final startScreen = transform.sketchToScreen(start.x, start.y);
      final endScreen = transform.sketchToScreen(end.x, end.y);
      if (line.construction) {
        _drawDashedLine(canvas, startScreen, endScreen, linePaint);
      } else {
        canvas.drawLine(startScreen, endScreen, linePaint);
      }
    }

    for (final circle in controller.circles.values) {
      final center = controller.points[circle.centerPointId];
      final radiusPoint = controller.points[circle.radiusPointId];
      if (center == null || radiusPoint == null) continue;
      final radius = math.sqrt(
        math.pow(radiusPoint.x - center.x, 2) + math.pow(radiusPoint.y - center.y, 2),
      );
      if (controller.isReferenceHelper(circle.id)) {
        canvas.drawCircle(transform.sketchToScreen(center.x, center.y), radius * transform.pixelsPerUnit, referencePaint);
        continue;
      }
      final circleIsSelected = isSelected(SelectionKind.circle, circle.id) ||
          constraintReferencedPointIds.contains(circle.centerPointId) ||
          constraintReferencedPointIds.contains(circle.radiusPointId);
      final isHovered = hovered?.kind == SelectionKind.circle && hovered!.id == circle.id;
      // Same colours as the Line loop above, a Circle's centre and radius Points being its defining Points.
      final circleIsOverConstrained = controller.isPointForcedOverConstrained(circle.centerPointId) ||
          controller.isPointForcedOverConstrained(circle.radiusPointId);
      final circleIsFullyConstrained =
          controller.isEntityFullyConstrained([circle.centerPointId, circle.radiusPointId]);
      final circlePaint = Paint()
        ..color = circleIsSelected
            ? _selectedColor
            : isHovered
                ? _hoverColor
                : circleIsOverConstrained
                    ? _overConstrainedColor
                    : circle.construction
                        ? _constructionColor
                        : circleIsFullyConstrained
                            ? _fullyConstrainedColor
                            : _unconstrainedColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = circleIsSelected || isHovered ? _lineStrokeWidthEmphasis : _lineStrokeWidth;
      final centerScreen = transform.sketchToScreen(center.x, center.y);
      final radiusPixels = radius * transform.pixelsPerUnit;
      if (circle.construction) {
        _drawDashedCircle(canvas, centerScreen, radiusPixels, circlePaint);
      } else {
        canvas.drawCircle(centerScreen, radiusPixels, circlePaint);
      }
    }

    for (final arc in controller.arcs.values) {
      final center = controller.points[arc.centerPointId];
      final start = controller.points[arc.startPointId];
      final end = controller.points[arc.endPointId];
      if (center == null || start == null || end == null) continue;
      final radius = math.sqrt(math.pow(start.x - center.x, 2) + math.pow(start.y - center.y, 2));
      if (controller.isReferenceHelper(arc.id)) {
        final centreScreen = transform.sketchToScreen(center.x, center.y);
        final startAngle = math.atan2(-(start.y - center.y), start.x - center.x);
        final endAngle = math.atan2(-(end.y - center.y), end.x - center.x);
        var sweep = startAngle - endAngle; // the arc runs counter-clockwise in the sketch, which is clockwise on a y-down screen: from the end back to the start
        if (sweep <= 0) sweep += 2 * math.pi;
        canvas.drawArc(Rect.fromCircle(center: centreScreen, radius: radius * transform.pixelsPerUnit), endAngle, sweep, false, referencePaint);
        continue;
      }
      final arcIsSelected = isSelected(SelectionKind.arc, arc.id) ||
          constraintReferencedPointIds.contains(arc.centerPointId) ||
          constraintReferencedPointIds.contains(arc.startPointId) ||
          constraintReferencedPointIds.contains(arc.endPointId);
      final isHovered = hovered?.kind == SelectionKind.arc && hovered!.id == arc.id;
      // Same per-entity DOF preview as Circle above, treating an Arc's
      // center/start pair and center/end pair as its two defining
      // segments - over-constrained if either is, fully constrained only
      // if both are (the two DistanceConstraints are independent - see
      // the backend's `app.sketch.models.Arc` docstring).
      final arcIsOverConstrained = controller.isPointForcedOverConstrained(arc.centerPointId) ||
          controller.isPointForcedOverConstrained(arc.startPointId) ||
          controller.isPointForcedOverConstrained(arc.endPointId);
      final arcIsFullyConstrained =
          controller.isEntityFullyConstrained([arc.centerPointId, arc.startPointId, arc.endPointId]);
      final arcPaint = Paint()
        ..color = arcIsSelected
            ? _selectedColor
            : isHovered
                ? _hoverColor
                : arcIsOverConstrained
                    ? _overConstrainedColor
                    : arc.construction
                        ? _constructionColor
                        : arcIsFullyConstrained
                            ? _fullyConstrainedColor
                            : _unconstrainedColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = arcIsSelected || isHovered ? _lineStrokeWidthEmphasis : _lineStrokeWidth;
      final centerScreen = transform.sketchToScreen(center.x, center.y);
      final radiusPixels = radius * transform.pixelsPerUnit;
      final rect = Rect.fromCircle(center: centerScreen, radius: radiusPixels);
      final (startAngle, sweepAngle) =
          _arcScreenAngles(center.x, center.y, start.x, start.y, end.x, end.y);
      if (arc.construction) {
        _drawDashedArc(canvas, rect, startAngle, sweepAngle, arcPaint);
      } else {
        canvas.drawArc(rect, startAngle, sweepAngle, false, arcPaint);
      }
    }

    for (final ellipse in controller.ellipses.values) {
      final center = controller.points[ellipse.centerPointId];
      final major = controller.points[ellipse.majorPointId];
      if (center == null || major == null) continue;
      final minor = controller.points[ellipse.minorPointId];
      if (minor == null) continue;
      final majorRadius = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
      final minorRadius = math.sqrt(math.pow(minor.x - center.x, 2) + math.pow(minor.y - center.y, 2));
      final rotation = math.atan2(major.y - center.y, major.x - center.x);
      final ellipseIsSelected = isSelected(SelectionKind.ellipse, ellipse.id);
      final isHovered = hovered?.kind == SelectionKind.ellipse && hovered!.id == ellipse.id;
      // Same per-entity DOF preview as Circle above, now checking both the
      // major-axis AND minor-axis segments (feedback round: the minor axis
      // is real, solver-tracked geometry too, see the Ellipse class's
      // docstring - it's no longer excluded from this coloring).
      final ellipseIsOverConstrained = controller.isPointForcedOverConstrained(ellipse.centerPointId) ||
          controller.isPointForcedOverConstrained(ellipse.majorPointId) ||
          controller.isPointForcedOverConstrained(ellipse.minorPointId);
      final ellipseIsFullyConstrained = controller
          .isEntityFullyConstrained([ellipse.centerPointId, ellipse.majorPointId, ellipse.minorPointId]);
      final ellipsePaint = Paint()
        ..color = ellipseIsSelected
            ? _selectedColor
            : isHovered
                ? _hoverColor
                : ellipseIsOverConstrained
                    ? _overConstrainedColor
                    : ellipse.construction
                        ? _constructionColor
                        : ellipseIsFullyConstrained
                            ? _fullyConstrainedColor
                            : _unconstrainedColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = ellipseIsSelected || isHovered ? _lineStrokeWidthEmphasis : _lineStrokeWidth;
      final centerScreen = transform.sketchToScreen(center.x, center.y);
      final majorRadiusPixels = majorRadius * transform.pixelsPerUnit;
      final minorRadiusPixels = minorRadius * transform.pixelsPerUnit;
      final ovalRect = Rect.fromCenter(
        center: Offset.zero,
        width: majorRadiusPixels * 2,
        height: minorRadiusPixels * 2,
      );
      canvas.save();
      canvas.translate(centerScreen.dx, centerScreen.dy);
      // Undoes ViewTransform.sketchToScreen's Y-flip, same reasoning as
      // [_arcScreenAngles]'s own negation.
      canvas.rotate(-rotation);
      if (ellipse.construction) {
        _drawDashedOval(canvas, ovalRect, ellipsePaint);
      } else {
        canvas.drawOval(ovalRect, ellipsePaint);
      }
      canvas.restore();
    }

    for (final ellipseArc in controller.ellipseArcs.values) {
      final center = controller.points[ellipseArc.centerPointId];
      final major = controller.points[ellipseArc.majorPointId];
      final minorPoint = controller.points[ellipseArc.minorPointId];
      final start = controller.points[ellipseArc.startPointId];
      final end = controller.points[ellipseArc.endPointId];
      if (center == null || major == null || minorPoint == null || start == null || end == null) continue;
      final majorRadius = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
      final minorRadius = math.sqrt(math.pow(minorPoint.x - center.x, 2) + math.pow(minorPoint.y - center.y, 2));
      if (majorRadius < 1e-9 || minorRadius < 1e-9) continue;
      final rotation = math.atan2(major.y - center.y, major.x - center.x);
      final ellipseArcIsSelected = isSelected(SelectionKind.ellipseArc, ellipseArc.id);
      final isHovered = hovered?.kind == SelectionKind.ellipseArc && hovered!.id == ellipseArc.id;
      final ellipseArcIsOverConstrained = controller.isPointForcedOverConstrained(ellipseArc.centerPointId) ||
              controller.isPointForcedOverConstrained(ellipseArc.majorPointId) ||
              controller.isPointForcedOverConstrained(ellipseArc.minorPointId) ||
              controller.isPointForcedOverConstrained(ellipseArc.startPointId) ||
              controller.isPointForcedOverConstrained(ellipseArc.endPointId);
      final ellipseArcIsFullyConstrained = controller.isEntityFullyConstrained([
        ellipseArc.centerPointId,
        ellipseArc.majorPointId,
        ellipseArc.minorPointId,
        ellipseArc.startPointId,
        ellipseArc.endPointId,
      ]);
      final ellipseArcPaint = Paint()
        ..color = ellipseArcIsSelected
            ? _selectedColor
            : isHovered
                ? _hoverColor
                : ellipseArcIsOverConstrained
                    ? _overConstrainedColor
                    : ellipseArc.construction
                        ? _constructionColor
                        : ellipseArcIsFullyConstrained
                            ? _fullyConstrainedColor
                            : _unconstrainedColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = ellipseArcIsSelected || isHovered ? _lineStrokeWidthEmphasis : _lineStrokeWidth;
      final centerScreen = transform.sketchToScreen(center.x, center.y);
      final majorRadiusPixels = majorRadius * transform.pixelsPerUnit;
      final minorRadiusPixels = minorRadius * transform.pixelsPerUnit;
      final ovalRect = Rect.fromCenter(
        center: Offset.zero,
        width: majorRadiusPixels * 2,
        height: minorRadiusPixels * 2,
      );
      final (screenStartAngle, screenSweepAngle) = _ellipseArcScreenAngles(
        center.x,
        center.y,
        major.x,
        major.y,
        minorRadius,
        start.x,
        start.y,
        end.x,
        end.y,
      );
      canvas.save();
      canvas.translate(centerScreen.dx, centerScreen.dy);
      canvas.rotate(-rotation);
      if (ellipseArc.construction) {
        _drawDashedArc(canvas, ovalRect, screenStartAngle, screenSweepAngle, ellipseArcPaint);
      } else {
        canvas.drawArc(ovalRect, screenStartAngle, screenSweepAngle, false, ellipseArcPaint);
      }
      canvas.restore();
    }

    for (final spline in controller.splines.values) {
      final segments = spline.segments();
      final screenPoints = <Offset>[];
      for (final segment in segments) {
        final p0 = controller.points[segment.$1];
        final p1 = controller.points[segment.$2];
        final p2 = controller.points[segment.$3];
        final p3 = controller.points[segment.$4];
        if (p0 == null || p1 == null || p2 == null || p3 == null) {
          screenPoints.clear();
          break;
        }
        if (screenPoints.isEmpty) screenPoints.add(transform.sketchToScreen(p0.x, p0.y));
        screenPoints.add(transform.sketchToScreen(p1.x, p1.y));
        screenPoints.add(transform.sketchToScreen(p2.x, p2.y));
        screenPoints.add(transform.sketchToScreen(p3.x, p3.y));
      }
      if (screenPoints.isEmpty) continue;

      final splineIsSelected = isSelected(SelectionKind.spline, spline.id);
      final isHovered = hovered?.kind == SelectionKind.spline && hovered!.id == spline.id;
      // Same rule as the other curved entities above: red if any through-point is flagged, green only when none of them is free.
      final splineIsOverConstrained = spline.throughPointIds.any(controller.isPointForcedOverConstrained);
      final splineIsFullyConstrained = controller.isEntityFullyConstrained(spline.throughPointIds);

      final splinePaint = Paint()
        ..color = splineIsSelected
            ? _selectedColor
            : isHovered
                ? _hoverColor
                : splineIsOverConstrained
                    ? _overConstrainedColor
                    : spline.construction
                        ? _constructionColor
                        : splineIsFullyConstrained
                            ? _fullyConstrainedColor
                            : _unconstrainedColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = splineIsSelected || isHovered ? _lineStrokeWidthEmphasis : _lineStrokeWidth;

      final path = Path()..moveTo(screenPoints[0].dx, screenPoints[0].dy);
      for (var i = 1; i < screenPoints.length; i += 3) {
        path.cubicTo(
          screenPoints[i].dx,
          screenPoints[i].dy,
          screenPoints[i + 1].dx,
          screenPoints[i + 1].dy,
          screenPoints[i + 2].dx,
          screenPoints[i + 2].dy,
        );
      }
      if (spline.construction) {
        _drawDashedPath(canvas, path, splinePaint);
      } else {
        canvas.drawPath(path, splinePaint);
      }
    }

    for (final text in controller.texts.values) {
      final contours = controller.textAbsoluteContours(text);
      if (contours == null) continue;

      final path = Path()..fillType = PathFillType.evenOdd;
      for (final contour in contours) {
        final outerScreen = [for (final p in contour.outer) transform.sketchToScreen(p.$1, p.$2)];
        if (outerScreen.isEmpty) continue;
        path.moveTo(outerScreen[0].dx, outerScreen[0].dy);
        for (var i = 1; i < outerScreen.length; i++) {
          path.lineTo(outerScreen[i].dx, outerScreen[i].dy);
        }
        path.close();
        for (final hole in contour.holes) {
          final holeScreen = [for (final p in hole) transform.sketchToScreen(p.$1, p.$2)];
          if (holeScreen.isEmpty) continue;
          path.moveTo(holeScreen[0].dx, holeScreen[0].dy);
          for (var i = 1; i < holeScreen.length; i++) {
            path.lineTo(holeScreen[i].dx, holeScreen[i].dy);
          }
          path.close();
        }
      }

      final textIsSelected = isSelected(SelectionKind.text, text.id);
      final isHovered = hovered?.kind == SelectionKind.text && hovered!.id == text.id;
      // Text's only defining Point is its anchor (see SketchTextView's own
      // doc comment - glyph geometry is never decomposed into Points).
      final textIsOverConstrained = controller.isPointForcedOverConstrained(text.anchorPointId);
      final textIsFullyConstrained = controller.isPointFullyConstrained(text.anchorPointId);
      final textColor = textIsSelected
          ? _selectedColor
          : isHovered
              ? _hoverColor
              : textIsOverConstrained
                  ? _overConstrainedColor
                  : text.construction
                      ? _constructionColor
                      : textIsFullyConstrained
                          ? _fullyConstrainedColor
                          : _unconstrainedColor;

      // Unlike every other entity here, Text is rendered as a filled
      // shape (a translucent preview of the material that will actually
      // be cut/embossed - see the profile-fill rendering above, the only
      // other filled rendering in this file) rather than a bare outline -
      // a stroke-only "T" would be much harder to read as a solid letter.
      // Dashing (this file's usual construction-geometry cue) has no
      // meaningful analogue for a fill, so construction status here is
      // signalled by color alone, same as every other entity's own color
      // ternary above.
      canvas.drawPath(path, Paint()..color = textColor.withValues(alpha: 0.55)..style = PaintingStyle.fill);
      canvas.drawPath(
        path,
        Paint()
          ..color = textColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = textIsSelected || isHovered ? _lineStrokeWidthEmphasis : _lineStrokeWidth,
      );

      // 3D-viewport Text tool round (`docs/text-tool-3d-viewport-scope.md`
      // §2.3): the resize/position handles' own construction-line
      // bounding box, center lines, and width/height dimensions - only
      // for the *currently selected* Text (mirrors why the handles
      // themselves are only ever hit-tested for the current [selection] -
      // see [SketchController.textResizeHandleGrabTargetAt]'s own doc
      // comment), so an idle sketch full of Text entities doesn't get
      // cluttered with a box around every single one. Deliberately a pure
      // paint-time overlay, not real Line/Point entities - see
      // [SketchController.textBox]'s own doc comment: a real
      // construction Line loop would contradict `TextEntity`'s own
      // "never decomposed into Points/Lines" design.
      if (textIsSelected) {
        final box = controller.textBox(text);
        final centerHandle = controller.textCenterHandle(text);
        final resizeHandle = controller.textResizeHandle(text);
        if (box != null && centerHandle != null && resizeHandle != null) {
          // Turned with the text: bottom left, bottom right, top right, top left as it reads.
          final corners = [for (final p in box) transform.sketchToScreen(p.$1, p.$2)];
          final [bottomLeft, bottomRight, topRight, topLeft] = corners;
          final center = transform.sketchToScreen(centerHandle.x, centerHandle.y);
          final resizeScreen = transform.sketchToScreen(resizeHandle.x, resizeHandle.y);

          final boxPaint = Paint()
            ..color = _constructionColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = _lineStrokeWidth;
          _drawDashedPath(canvas, Path()..addPolygon(corners, true), boxPaint);

          final centerLinePaint = Paint()
            ..color = _constructionColor.withValues(alpha: 0.6)
            ..style = PaintingStyle.stroke
            ..strokeWidth = _lineStrokeWidth;
          for (final (from, to) in [
            ((topLeft + bottomLeft) / 2, (topRight + bottomRight) / 2),
            ((topLeft + topRight) / 2, (bottomLeft + bottomRight) / 2),
          ]) {
            _drawDashedPath(
              canvas,
              Path()
                ..moveTo(from.dx, from.dy)
                ..lineTo(to.dx, to.dy),
              centerLinePaint,
            );
          }

          // The box's width and height, each set off its edge away from the middle.
          void dimension(Offset from, Offset to, double offset, double length) {
            final middle = (from + to) / 2;
            final away = middle - center;
            _drawDimensionLabel(
              canvas,
              away.distance < 1e-6 ? middle : middle + away / away.distance * offset,
              length.toStringAsFixed(1),
              _constructionColor,
              plainBlackText: true,
            );
          }

          double side(int a, int b) => math.sqrt(math.pow(box[b].$1 - box[a].$1, 2) + math.pow(box[b].$2 - box[a].$2, 2));
          dimension(bottomLeft, bottomRight, 14, side(0, 1));
          dimension(bottomRight, topRight, 22, side(1, 2));

          // Center (position) handle - dragging it is the ordinary
          // anchor-Point grab/drop gesture (see [SketchController.
          // textCenterHandle]'s own doc comment); drawn as a small
          // diamond, distinct from the corner handle's square, so the two
          // read as different affordances at a glance.
          final centerHandlePaint = Paint()
            ..color = _selectedColor
            ..style = PaintingStyle.fill;
          const handleHalfSize = 5.0;
          canvas.drawPath(
            Path()
              ..moveTo(center.dx, center.dy - handleHalfSize)
              ..lineTo(center.dx + handleHalfSize, center.dy)
              ..lineTo(center.dx, center.dy + handleHalfSize)
              ..lineTo(center.dx - handleHalfSize, center.dy)
              ..close(),
            centerHandlePaint,
          );

          // Corner (size) handle - see [SketchController.
          // beginTextResizeDrag]'s own doc comment for the drag itself.
          final resizeHandlePaint = Paint()
            ..color = _selectedColor
            ..style = PaintingStyle.fill;
          canvas.drawRect(
            Rect.fromCenter(center: resizeScreen, width: handleHalfSize * 2, height: handleHalfSize * 2),
            resizeHandlePaint,
          );
        }
      }
    }

    final originId = controller.originPointId;
    if (originId != null) {
      final origin = controller.points[originId];
      if (origin != null) {
        final isSnappingToOrigin = controller.isHoveringOrigin;
        final originIsSelected = isSelected(SelectionKind.point, originId);
        final isHovered = hovered?.kind == SelectionKind.point && hovered!.id == originId;
        Color color = Colors.indigo;
        if (isSnappingToOrigin) {
          color = Colors.green;
        } else if (originIsSelected) {
          color = _selectedColor;
        } else if (isHovered) {
          color = _hoverColor;
        }
        final originPaint = Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5;
        final halfSize = isSnappingToOrigin ? _originHalfSizeSnapping : _originHalfSize;
        final originScreen = transform.sketchToScreen(origin.x, origin.y);
        canvas.drawRect(
          Rect.fromCenter(center: originScreen, width: halfSize * 2, height: halfSize * 2),
          originPaint,
        );
      }
    }

    final chainFirstId = controller.chainFirstPointId;
    final isSnapping = controller.isHoveringChainStart;
    final circleCenterId = controller.circleCenterPointId;
    final arcCenterId = controller.arcCenterPointId;
    final arcStartId = controller.arcStartPointId;
    final polygonCenterId = controller.polygonCenterPointId;
    final slotCenter1Id = controller.slotCenter1PointId;
    final slotCenter2Id = controller.slotCenter2PointId;
    final ellipseCenterId = controller.ellipseCenterPointId;
    final ellipseMajorId = controller.ellipseMajorPointId;
    final splineThroughIds = controller.splineInProgress ? controller.splineThroughPointIds : const <String>[];
    // On-device feedback: a Circle's/Polygon's own centre Point used to be
    // drawn unconditionally, every frame - now hidden unless hover-revealed
    // (SketchController.revealedShapeCenterPointId) or selected, to avoid
    // clutter (see that getter's own doc comment).
    final shapeCenterIds = <String>{
      for (final circle in controller.circles.values) circle.centerPointId,
      for (final polygon in controller.polygons.values) polygon.centerPointId,
    };
    final revealedShapeCenterId = controller.revealedShapeCenterPointId;
    for (final point in controller.points.values) {
      if (point.id == originId) continue; // Drawn separately above, as a square marker.
      if (controller.isAxisTip(point.id)) continue; // an axis Line's tip is never shown (docs/origin-scope.md 5.4)
      if (controller.isReferenceHelper(point.id)) {
        // the part's own corner / hole centre the sketch uses: lit quietly, no handle
        canvas.drawCircle(transform.sketchToScreen(point.x, point.y), _pointRadius * 0.9, Paint()..color = referenceHelperColor);
        continue;
      }
      final isChainStart = controller.chainInProgress && point.id == chainFirstId;
      final isCircleCenter = controller.circleInProgress && point.id == circleCenterId;
      final isArcAnchor = controller.arcInProgress && (point.id == arcCenterId || point.id == arcStartId);
      final isPolygonCenter = controller.polygonInProgress && point.id == polygonCenterId;
      final isSlotAnchor =
          controller.slotInProgress && (point.id == slotCenter1Id || point.id == slotCenter2Id);
      final isEllipseAnchor = controller.ellipseInProgress &&
          (point.id == ellipseCenterId || point.id == ellipseMajorId);
      final isSplineThroughPoint = splineThroughIds.contains(point.id);
      final pointIsGrabbed = controller.draggingPointId == point.id;
      final pointIsSelected = isSelected(SelectionKind.point, point.id);
      final isHovered = hovered?.kind == SelectionKind.point && hovered!.id == point.id;
      if (shapeCenterIds.contains(point.id) &&
          !isCircleCenter &&
          !isPolygonCenter &&
          point.id != revealedShapeCenterId &&
          !pointIsSelected &&
          !pointIsGrabbed) {
        continue;
      }
      final screenPos = transform.sketchToScreen(point.x, point.y);
      Color color = _unconstrainedColor;
      double radius = _pointRadius;
      if (pointIsGrabbed) {
        color = _grabbedColor;
        radius = _pointRadiusSelected;
      } else if (isChainStart) {
        color = isSnapping ? Colors.green : Colors.deepOrange;
        radius = isSnapping ? _pointRadiusSnapping : _pointRadiusEmphasis;
      } else if (isCircleCenter ||
          isArcAnchor ||
          isPolygonCenter ||
          isSlotAnchor ||
          isEllipseAnchor ||
          isSplineThroughPoint) {
        color = Colors.deepOrange;
        radius = _pointRadiusEmphasis;
      } else if (controller.isPointForcedOverConstrained(point.id)) {
        // Phase 3 (3.2): flags exactly the Points [beginPointDrag]/
        // [beginLineDrag] refuse to grab - see those methods' own doc
        // comments in sketch_controller.dart.
        color = _overConstrainedColor;
        radius = _pointRadiusEmphasis;
      } else if (pointIsSelected) {
        color = _selectedColor;
        radius = _pointRadiusSelected;
      } else if (isHovered) {
        color = _hoverColor;
        radius = _pointRadiusEmphasis;
      } else if (controller.isPointFullyConstrained(point.id)) {
        // Phase 3 (3.1): same rule as the Line/Circle loops above (the last solve converged and the backend does not list
        // the Point as free), applied to a standalone Point too.
        color = _fullyConstrainedColor;
      }
      canvas.drawCircle(screenPos, radius, Paint()..color = color);
    }

    _paintFlaggedReferencePoints(canvas);
    _paintPolygonGuideCircles(canvas);
    if (labelsVisible) {
      _paintDimensionOverlays(canvas);
      _paintOffsetGroupDimensions(canvas);
      _paintReferenceDimensions(canvas);
    }
    _paintGhosts(canvas);
    _paintInProgressConstructionPicks(canvas);
    _paintMidpointSnapIndicator(canvas);
    _paintSnapCandidateHighlight(canvas);
    _paintAutoCoincidentIndicator(canvas);
    _paintMergeKeepRing(canvas);
    _paintAlignmentGuides(canvas);
    _paintActiveDrawGhost(canvas);
    _paintLineInferenceMarker(canvas);
    _paintOffsetPreviewGhosts(canvas);
    _paintPatternMirrorGhosts(canvas);

    // Bug-fix round: the cursor's sketch-space position is never itself
    // touched by panning/zooming (see SketchController's class doc
    // comment), so it can end up off-canvas once the view has panned/
    // zoomed away from it - rather than force it back on-screen (which is
    // what used to cause the reported "jumps to the middle" glitch), it
    // simply stops rendering until the next cursor-moving interaction
    // (see SketchController.isCursorVisible/moveCursorRelative).
    //
    // Also hidden entirely while something is grabbed via drag mode (see
    // SketchController.isEntityGrabbed) - the grabbed entity's own
    // highlight (see _grabbedColor above) *is* the cursor at that point,
    // showing both would be redundant/confusing.
    if (!hideCrosshair && controller.isCursorVisible(size, transform) && !controller.isEntityGrabbed) {
      final cursorScreen = transform.sketchToScreen(controller.cursorX, controller.cursorY);
      final crosshairPaint = Paint()
        ..color = controller.mode == SketchMode.draw ? _sketchingCursorColor : _selectCursorColor
        ..strokeWidth = 1.5;
      const armLength = 12.0;
      canvas.drawLine(
        cursorScreen.translate(-armLength, 0),
        cursorScreen.translate(armLength, 0),
        crosshairPaint,
      );
      canvas.drawLine(
        cursorScreen.translate(0, -armLength),
        cursorScreen.translate(0, armLength),
        crosshairPaint,
      );
      canvas.drawCircle(cursorScreen, 3, crosshairPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _SketchPainter oldDelegate) => true;
}
