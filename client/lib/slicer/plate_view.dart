/// The printer's plate with the parts on it. The sums are in `plate_geometry.dart`; the state is the controller's.
///
/// The plate itself is drawn flat on the canvas, under the 3D parts: the camera never goes below it, so nothing on the plate can be hidden
/// by it. That keeps its thin lines sharp, and it still shows on a device without 3D.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter_scene/scene.dart' hide Material;
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../mesh_viewer/mesh_data.dart';
import '../mesh_viewer/mesh_viewer_preferences.dart';
import '../mesh_viewer/mesh_viewer_render.dart';
import '../viewport3d/controls_preferences.dart';
import '../viewport3d/gpu_unavailable.dart';
import '../viewport3d/mouse_navigation.dart';
import '../viewport3d/scene_preferences.dart';
import '../viewport3d/view_preferences.dart' show vector4FromHex;
import 'layer_view.dart';
import 'part_placement.dart';
import 'plate_geometry.dart';
import 'plate_layout.dart' show CopiesPlan, lineUp;
import 'slicer_api.dart';
import 'slicer_controller.dart';
import 'slicer_format.dart' show formatNumber;
import 'slicer_part.dart';

/// The plate's colours. Dark in every home style, as in the app's other 3D views.
const Color _background = Color(0xFF1B2128);
const Color _plate = Color(0xFF2C333D);
const Color _gridLine = Color(0xFF414B57);
const Color _edge = Color(0xFF3AA7DC);
const Color _keepClear = Color(0xFFD9534F);
const Color _label = Color(0xFFC3CCD5);
const String _partHex = '#BFC1BC';
const String _selectedHex = '#9CC9E0';
const String _badHex = '#D9534F';

/// How near a finger or a mouse must come to the ring, or to a small part, and how far it moves before it is a drag and not a tap.
double _reach(bool touch) => touch ? 24 : 10;
double _slop(bool touch) => touch ? 10 : 3;

class PlateView extends StatefulWidget {
  const PlateView({super.key, required this.slicer, this.layers});

  /// The print's layers, drawn in place of the parts while they are looked at. The view can then only be turned, moved and zoomed.
  final LayerView? layers;

  /// Its owner builds this again whenever it changes.
  final SlicerController slicer;

  PrinterDetails get printer => slicer.printer!;

  /// Drawn where each part's matrix puts it.
  List<PlatePart> get parts => slicer.parts;

  @override
  State<PlateView> createState() => PlateViewState();
}

/// How many triangles one part may be drawn with, for all of [parts] together to have no more than [most]. Simple parts keep all of theirs:
/// what they leave goes to the detailed ones.
@visibleForTesting
int trianglesEach(List<int> parts, int most) {
  final sorted = [...parts]..sort();
  var left = most;
  for (final (i, triangles) in sorted.indexed) {
    final share = left ~/ (sorted.length - i);
    if (triangles > share) return math.max(1, share);
    left -= triangles;
  }
  return math.max(1, sorted.lastOrNull ?? 1);
}

class PlateViewState extends State<PlateView> {
  final PlateCamera _camera = PlateCamera();
  final Map<int, Offset> _touches = {};

  /// One finger or the main mouse button, from down to up. What it drags is settled once it has moved a little.
  ({int pointer, Offset at, bool touch, _Drag? drag})? _press;

  /// The lines the dragged part is held to: through the middle of the plate or of another part, or along its side.
  ({double? x, double? y}) _lines = (x: null, y: null);

  /// The printer the plate was drawn for: the slicer itself is changed in place.
  late String _printerId = widget.printer.id;
  final MiddleDoubleClickDetector _middleDoubleClick = MiddleDoubleClickDetector();

  Scene? _scene;
  String? _gpuUnavailable;

  /// Each part's own node, by part id, with the shape it shows.
  final Map<int, ({Node node, List<Geometry> shape, PhysicallyBasedMaterial material})> _nodes = {};

  /// What each mesh was made into for the graphics chip, with one triangle drawn in so many. Copies share it.
  final Map<DecodedMesh, ({int every, List<Geometry> pieces})> _shapes = {};
  Size _size = Size.zero;
  final LayerPainting _painting = LayerPainting();

  /// False until the user zooms or moves the view: until then a new size shows the whole plate again.
  bool _moved = false;
  late PlateBounds _bounds = PlateBounds.of(widget.printer.outline);
  late List<PlateLine> _grid = plateGrid(widget.printer.outline);

  @override
  void initState() {
    super.initState();
    ensureSceneResourcesLoaded().then((_) {
      if (!mounted) return;
      setState(() {
        final scene = _scene = Scene()
          // The same two switches as the app's other viewports: see mesh_viewer_screen.dart.
          ..reversedDepth = false
          ..debugCheckCoplanarOverlaps = false;
        applySceneLighting(scene, ScenePreferences.defaultLightIntensity);
        // That light comes from high y. Here up is z, and the front of the part should not be the dark side.
        scene.directionalLight = DirectionalLight(
          direction: vm.Vector3(0.45, 0.6, -1),
          color: vm.Vector3(1, 1, 1),
          intensity: ScenePreferences.defaultLightIntensity,
        );
        _syncParts();
      });
    }).catchError((Object error) {
      if (mounted) setState(() => _gpuUnavailable = error.toString());
    });
  }

  @override
  void didUpdateWidget(PlateView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_printerId != widget.printer.id) {
      _printerId = widget.printer.id;
      _bounds = PlateBounds.of(widget.printer.outline);
      _grid = plateGrid(widget.printer.outline);
      _moved = false;
      _frame();
    }
    // A finger that was dragging a part is not let go on the plate again.
    if (widget.layers != null && oldWidget.layers == null) _endPress(keep: false);
    _syncParts();
  }

  /// Makes the scene match [PlateView.parts]. Moving a part only moves its node: its shape is not built again.
  void _syncParts() {
    final scene = _scene;
    if (scene == null) return;
    final parts = widget.parts;
    // As many triangles as one part may have, also when many parts share them.
    final each = trianglesEach([for (final part in parts) part.model.mesh.triangleCount], MeshViewerPreferences.maxTriangles);
    final used = {for (final plate in widget.slicer.plates) for (final part in plate.parts) part.model.mesh};
    _shapes.removeWhere((mesh, _) => !used.contains(mesh));
    final shapes = {for (final part in parts) part.id: _shapeOf(part.model.mesh, (part.model.mesh.triangleCount / each).ceil())};
    for (final id in _nodes.keys.toList()) {
      if (!identical(shapes[id], _nodes[id]!.shape)) scene.remove(_nodes.remove(id)!.node);
    }
    for (final part in parts) {
      final known = _nodes[part.id];
      if (known != null) {
        known.node.localTransform = part.matrix.clone();
        known.material.baseColorFactor = vector4FromHex(_hex(part));
        continue;
      }
      final material = PhysicallyBasedMaterial()
        ..baseColorFactor = vector4FromHex(_hex(part))
        ..roughnessFactor = 0.7
        ..metallicFactor = 0
        ..doubleSided = true;
      final node = Node(name: 'part-${part.id}', localTransform: part.matrix.clone()), shape = shapes[part.id]!;
      for (final piece in shape) {
        node.add(Node(mesh: Mesh(piece, material)));
      }
      scene.add(node);
      _nodes[part.id] = (node: node, shape: shape, material: material);
    }
  }

  List<Geometry> _shapeOf(DecodedMesh mesh, int every) {
    final known = _shapes[mesh];
    if (known != null && known.every == every) return known.pieces;
    final drawn = every == 1 ? mesh : decimateToTriangleBudget(mesh, (mesh.triangleCount / every).ceil());
    final pieces = [for (final node in buildMeshViewerNodes(drawn, [PhysicallyBasedMaterial()])) node.mesh!.primitives.single.geometry];
    _shapes[mesh] = (every: every, pieces: pieces);
    return pieces;
  }

  String _hex(PlatePart part) => part.problem != null ? _badHex : (part.id == widget.slicer.selected?.id ? _selectedHex : _partHex);

  void _frame({bool fromFront = false}) {
    if (!_size.isEmpty) _camera.showPlate(_bounds, widget.printer.heightMm, _size, fromFront: fromFront);
  }

  /// Shows the whole plate from the front again.
  void fit() => setState(() {
        _moved = false;
        _frame(fromFront: true);
      });

  vm.Ray _ray(Offset at) => _camera.orbit.cameraFor(_size).screenPointToRay(at, _size);

  /// The part under [at] and how high up it was touched. A finger may miss a small part by a little.
  ({PlatePart part, vm.Vector3 point, vm.Ray ray})? _partAt(Offset at, {required bool touch}) {
    ({PlatePart part, vm.Vector3 point, vm.Ray ray})? look(Offset at, {bool nearMiss = false}) {
      final ray = _ray(at);
      var nearest = double.infinity;
      PlatePart? found;
      for (final part in widget.parts) {
        final model = part.model;
        if (nearMiss && model.mesh.triangleCount > kLightTriangles) continue;
        final toModel = part.matrix.clone()..invert();
        final from = toModel.transformed3(ray.origin), direction = toModel.rotated3(ray.direction);
        if (!meetsBox(from, direction, model.min, model.max)) continue;
        final hit = firstHit([model.mesh.positions], from, direction);
        if (hit != null && hit.t < nearest) (nearest, found) = (hit.t, part);
      }
      return found == null ? null : (part: found, point: ray.origin + ray.direction * nearest, ray: ray);
    }

    if (look(at) case final hit?) return hit;
    if (!touch) return null;
    for (final far in const [0.5, 1.0]) {
      for (var i = 0; i < 8; i++) {
        if (look(at + Offset.fromDirection(i * math.pi / 4, 16 * far), nearMiss: true) case final hit?) return hit;
      }
    }
    return null;
  }

  /// Settles what a press that has begun to move drags: the ring, the selected part, or the view.
  _Drag _grip(Offset at, bool touch) {
    final slicer = widget.slicer, part = slicer.selected;
    if (part == null || !slicer.canMove || widget.layers != null) return const _TurnView();
    final start = part.placement;
    if (slicer.tool == PartTool.turn) {
      final ring = PlateProjector(_camera.orbit, _size).polygon(ringPoints(start));
      final on = rayAtHeight(_ray(at), 0);
      if (on != null && ring.isNotEmpty && distanceToRing(ring, at) <= _reach(touch)) {
        slicer.beginDrag(part);
        return _TurnPart(start, math.atan2(on.y - start.y, on.x - start.x));
      }
    }
    final hit = _partAt(at, touch: touch);
    if (hit == null || hit.part.id != part.id) return const _TurnView();
    // The point that was touched stays under the finger, whatever its height.
    final height = hit.point.z;
    final on = rayAtHeight(_ray(at), height), beside = rayAtHeight(_ray(at + const Offset(1, 0)), height);
    if (on == null || beside == null) return const _TurnView();
    slicer.beginDrag(part);
    final mmPerPixel = math.sqrt(math.pow(beside.x - on.x, 2) + math.pow(beside.y - on.y, 2));
    return _MovePart(start, on, height, math.min(3, 8 * mmPerPixel));
  }

  void _dragTo(_Drag drag, Offset at) {
    final slicer = widget.slicer;
    switch (drag) {
      case _TurnView():
        break;
      case _TurnPart(:final start, :final from):
        final on = rayAtHeight(_ray(at), 0);
        if (on == null) return;
        slicer.dragTo(start.turnedTo(ringAngle(start.turn, from, math.atan2(on.y - start.y, on.x - start.x))));
      case _MovePart(:final start, :final from, :final height, :final snap):
        final on = rayAtHeight(_ray(at), height);
        if (on == null) return; // above the horizon
        final others = [for (final part in widget.parts) if (part.id != slicer.selected?.id && part.problem != PlateProblem.waiting) part.placement];
        final to = lineUp(start.movedTo(start.x + on.x - from.x, start.y + on.y - from.y), _bounds.centre, others, snap);
        _lines = (x: to.x, y: to.y);
        slicer.dragTo(start.movedTo(to.at.x, to.at.y));
    }
  }

  void _endPress({required bool keep}) {
    final drag = _press?.drag;
    _press = null;
    _lines = (x: null, y: null);
    if (drag is _TurnPart || drag is _MovePart) widget.slicer.endDrag(keep: keep);
  }

  void _tap(Offset at, bool touch) {
    if (widget.layers != null) return;
    final slicer = widget.slicer;
    final hit = _partAt(at, touch: touch);
    if (hit != null && hit.part.id == slicer.selected?.id && slicer.tool == PartTool.layFlat) {
      unawaited(slicer.layOnFace(hit.ray));
    } else {
      slicer.select(hit?.part);
    }
  }

  void _down(PointerDownEvent event) {
    if (_middleDoubleClick.registerPress(event)) return fit();
    final touch = event.kind != PointerDeviceKind.mouse;
    if (touch) {
      _touches[event.pointer] = event.localPosition;
      // A second finger: the first was the start of a pinch, and must not have moved the part.
      if (_touches.length > 1) return _endPress(keep: false);
    } else if (event.buttons != kPrimaryMouseButton) {
      return;
    }
    _press ??= (pointer: event.pointer, at: event.localPosition, touch: touch, drag: null);
  }

  void _move(PointerMoveEvent event) {
    final press = _press;
    if (press != null && press.pointer == event.pointer) {
      if (press.touch) _touches[event.pointer] = event.localPosition;
      var drag = press.drag;
      var by = event.delta;
      if (drag == null) {
        by = event.localPosition - press.at;
        if (by.distance < _slop(press.touch)) return;
        drag = _grip(press.at, press.touch);
        _press = (pointer: press.pointer, at: press.at, touch: press.touch, drag: drag);
      }
      if (drag is! _TurnView) return _dragTo(drag, event.localPosition);
      if (!press.touch) by *= ControlsPreferences.orbitSpeed;
      return setState(() => _camera.turnBy(by.dx, by.dy));
    }
    if (event.kind == PointerDeviceKind.mouse) {
      final action = mouseNavActionForEvent(event);
      if (action == null) return;
      setState(() {
        switch (action) {
          case MouseNavAction.orbit:
            final by = event.delta * ControlsPreferences.orbitSpeed;
            _camera.turnBy(by.dx, by.dy);
          case MouseNavAction.pan:
            _moved = true;
            _camera.orbit.panByScreenDeltaUnderCursor(event.delta.dx, event.delta.dy, _size.height);
          case MouseNavAction.zoom:
            _moved = true;
            _camera.orbit.zoomByFactor(dragZoomFactor(event.delta.dy));
        }
      });
      return;
    }
    final before = _touches[event.pointer];
    if (before == null) return;
    _touches[event.pointer] = event.localPosition;
    if (_touches.length == 1) {
      setState(() => _camera.turnBy(event.delta.dx, event.delta.dy));
      return;
    }
    // Two fingers: their middle moves the view, the distance between them zooms.
    Offset middle(Iterable<Offset> points) => points.reduce((a, b) => a + b) / points.length.toDouble();
    double spread(Iterable<Offset> points) {
      final centre = middle(points);
      return points.map((p) => (p - centre).distance).reduce((a, b) => a + b);
    }

    final old = {..._touches, event.pointer: before}.values, now = _touches.values;
    final moved = middle(now) - middle(old);
    final wide = spread(old), wider = spread(now);
    setState(() {
      _moved = true;
      _camera.orbit.panByScreenDeltaUnderCursor(moved.dx, moved.dy, _size.height);
      if (wide > 1 && wider > 1) _camera.orbit.zoomByFactor(wide / wider);
    });
  }

  void _up(PointerEvent event) {
    _touches.remove(event.pointer);
    final press = _press;
    if (press == null || press.pointer != event.pointer) return;
    final cancelled = event is PointerCancelEvent;
    _endPress(keep: !cancelled);
    if (press.drag == null && !cancelled) _tap(press.at, press.touch);
  }

  void _signal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    setState(() {
      _moved = true;
      _camera.orbit.zoomByFactor(wheelZoomFactor(event.scrollDelta.dy, invert: ControlsPreferences.invertWheel));
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        if (size != _size) {
          final first = _size.isEmpty;
          _size = size;
          if (first || !_moved) _frame();
        }
        final top = widget.parts.fold(0.0, (highest, part) => part.topMm > highest ? part.topMm : highest);
        return Stack(
          fit: StackFit.expand,
          children: [
            Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: _down,
              onPointerMove: _move,
              onPointerUp: _up,
              onPointerCancel: _up,
              onPointerSignal: _signal,
              child: ClipRect(
                child: CustomPaint(
                  painter: PlatePainter(
                    camera: _camera,
                    scene: _scene,
                    printer: widget.printer,
                    bounds: _bounds,
                    grid: _grid,
                    showHeightLimit: showsHeightLimit(top, widget.printer.heightMm),
                    parts: widget.parts,
                    selected: widget.slicer.selected,
                    ring: widget.slicer.tool == PartTool.turn,
                    dragging: widget.slicer.dragging,
                    turning: _press?.drag is _TurnPart,
                    lines: _lines,
                    copies: widget.slicer.copiesPlan,
                    layers: widget.layers,
                    painting: _painting,
                  ),
                ),
              ),
            ),
            // The layers are drawn without it.
            if (_gpuUnavailable case final error? when widget.layers == null)
              Align(alignment: Alignment.bottomCenter, child: IgnorePointer(child: SizedBox(height: 64, child: gpuUnavailableMessage(context, error)))),
          ],
        );
      },
    );
  }
}

/// What a press drags.
sealed class _Drag {
  const _Drag();
}

class _TurnView extends _Drag {
  const _TurnView();
}

class _MovePart extends _Drag {
  const _MovePart(this.start, this.from, this.height, this.snap);

  final Placement start;
  final PlatePoint from;
  final double height;
  final double snap;
}

class _TurnPart extends _Drag {
  const _TurnPart(this.start, this.from);

  final Placement start;
  final double from;
}

double _ringRadius(Placement at) => math.max(at.foot.reach * 1.12 + 4, 12);

/// The ring round a part, lying on the plate.
List<vm.Vector3> ringPoints(Placement at) {
  final radius = _ringRadius(at);
  return [for (var i = 0; i < 72; i++) vm.Vector3(at.x + radius * math.cos(i * math.pi / 36), at.y + radius * math.sin(i * math.pi / 36), 0)];
}

class PlatePainter extends CustomPainter {
  const PlatePainter({
    required this.camera,
    required this.scene,
    required this.printer,
    required this.bounds,
    required this.grid,
    required this.showHeightLimit,
    this.parts = const [],
    this.selected,
    this.ring = false,
    this.dragging = false,
    this.turning = false,
    this.lines = (x: null, y: null),
    this.copies,
    this.layers,
    this.painting,
  });

  final PlateCamera camera;
  final Scene? scene;
  final PrinterDetails printer;
  final PlateBounds bounds;
  final List<PlateLine> grid;
  final bool showHeightLimit;
  final List<PlatePart> parts;
  final PlatePart? selected;
  final bool ring;
  final bool dragging;
  final bool turning;
  final ({double? x, double? y}) lines;

  /// Copies that are not made yet: only their outlines, on the plate and at their full height.
  final CopiesPlan? copies;

  final LayerView? layers;
  final LayerPainting? painting;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas.drawRect(Offset.zero & size, Paint()..color = _background);
    final to = PlateProjector(camera.orbit, size);
    vm.Vector3 at(PlatePoint p, [double z = 0]) => vm.Vector3(p.x, p.y, z);
    Path area(List<PlatePoint> points) => Path()..addPolygon(to.polygon([for (final p in points) at(p)]), true);
    void line(vm.Vector3 a, vm.Vector3 b, Paint paint) {
      if (to.line(a, b) case final ends?) canvas.drawLine(ends.$1, ends.$2, paint);
    }

    final plate = area(printer.outline);
    canvas.drawPath(plate, Paint()..color = _plate);
    final thin = Paint()
      ..color = _gridLine
      ..strokeWidth = 1;
    for (final l in grid) {
      line(at(l.a), at(l.b), thin);
    }
    for (final keepClear in printer.excluded) {
      final path = area(keepClear);
      canvas
        ..drawPath(path, Paint()..color = _keepClear.withValues(alpha: 0.28))
        ..drawPath(path, _stroke(_keepClear, 1));
    }
    canvas.drawPath(plate, _stroke(_edge, 1.5));
    _front(canvas, to);

    if (layers case final view?) {
      final right = vm.Vector3(-math.sin(camera.turn), math.cos(camera.turn), 0);
      painting?.paint(canvas, size, camera.orbit, right, vm.Vector3(bounds.centre.x, bounds.centre.y, 0), view);
      return;
    }

    final guide = _stroke(_edge, 1.5);
    if (lines.x case final x? when dragging) line(at((x: x, y: bounds.minY)), at((x: x, y: bounds.maxY)), guide);
    if (lines.y case final y? when dragging) line(at((x: bounds.minX, y: y)), at((x: bounds.maxX, y: y)), guide);
    for (final part in parts) {
      final bad = part.problem != null;
      if (!bad && part.id != selected?.id) continue;
      final path = area(part.placement.outline), color = bad ? _keepClear : _edge;
      canvas
        ..drawPath(path, Paint()..color = color.withValues(alpha: 0.25))
        ..drawPath(path, _stroke(color, 1.5));
    }

    final ghosts = [
      if (copies?.original case final moved?) (at: moved, fits: true),
      ...?copies?.ghosts,
    ];
    for (final ghost in ghosts) {
      final path = area(ghost.at.outline), color = ghost.fits ? _edge : _keepClear;
      canvas
        ..drawPath(path, Paint()..color = color.withValues(alpha: 0.18))
        ..drawPath(path, _stroke(color, 1.5));
    }

    scene?.render(camera.orbit.cameraFor(size), canvas, viewport: Offset.zero & size);

    for (final ghost in ghosts) {
      final top = ghost.at.foot.height, faint = _stroke((ghost.fits ? _edge : _keepClear).withValues(alpha: 0.5), 1);
      canvas.drawPath(Path()..addPolygon(to.polygon([for (final p in ghost.at.outline) at(p, top)]), true), faint);
    }
    if (showHeightLimit) {
      final faint = _stroke(_edge.withValues(alpha: 0.45), 1);
      final points = printer.outline;
      final every = (points.length / 8).ceil(); // a round plate has dozens of corners: a few uprights are enough
      for (var i = 0; i < points.length; i++) {
        line(at(points[i], printer.heightMm), at(points[(i + 1) % points.length], printer.heightMm), faint);
        if (i % every == 0) line(at(points[i]), at(points[i], printer.heightMm), faint);
      }
    }
    final chosen = selected;
    if (chosen != null && ring) _ring(canvas, to, chosen.placement);
    // Many red parts are seen well enough without a word on each.
    final few = parts.where((part) => part.problem != null).length <= 3;
    for (final part in parts) {
      if (part.problem case final problem? when few || part.id == chosen?.id) {
        _tag(canvas, size, to, part, problem.label, const Color(0xFFB93A36));
      } else if (dragging && part.id == chosen?.id) {
        final p = part.placement;
        final words = turning ? '${formatNumber(p.turn)}°' : 'X ${formatNumber(p.x, decimals: 1)}  Y ${formatNumber(p.y, decimals: 1)}';
        _tag(canvas, size, to, part, words, const Color(0xE0414B57));
      }
    }
  }

  void _ring(Canvas canvas, PlateProjector to, Placement at) {
    final line = to.polygon(ringPoints(at));
    if (line.isEmpty) return;
    canvas.drawPath(Path()..addPolygon(line, true), _stroke(_edge, 4));
    final (c, s) = cosSin(at.turn);
    final radius = _ringRadius(at);
    final knob = to.point(vm.Vector3(at.x + radius * c, at.y + radius * s, 0));
    if (knob == null) return;
    canvas
      ..drawCircle(knob, 9, Paint()..color = Colors.white)
      ..drawCircle(knob, 9, _stroke(_edge, 2));
  }

  /// A few words just above a part.
  void _tag(Canvas canvas, Size size, PlateProjector to, PlatePart part, String words, Color color) {
    final spot = to.point(vm.Vector3(part.placement.x, part.placement.y, part.topMm));
    if (spot == null) return;
    final text = TextPainter(
      text: TextSpan(text: words, style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
      textDirection: TextDirection.ltr,
    )..layout();
    final box = Size(text.width + 12, text.height + 6);
    // Kept in the picture: a tall part reaches out of it.
    final corner = Offset(
      (spot.dx - box.width / 2).clamp(4, math.max(4, size.width - box.width - 4)),
      (spot.dy - box.height - 14).clamp(4, math.max(4, size.height - box.height - 4)),
    );
    canvas.drawRRect(RRect.fromRectAndRadius(corner & box, const Radius.circular(4)), Paint()..color = color);
    text
      ..paint(canvas, corner + const Offset(6, 3))
      ..dispose();
  }

  static Paint _stroke(Color color, double width) => Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeWidth = width;

  /// The word FRONT, just off the front edge.
  void _front(Canvas canvas, PlateProjector to) {
    final spot = to.point(vm.Vector3(bounds.centre.x, bounds.minY - bounds.depth * 0.05, 0));
    if (spot == null) return;
    final text = TextPainter(
      text: const TextSpan(text: 'FRONT', style: TextStyle(color: _label, fontSize: 11, letterSpacing: 1)),
      textDirection: TextDirection.ltr,
    )..layout();
    text.paint(canvas, spot - Offset(text.width / 2, text.height / 2));
    text.dispose();
  }

  // The camera and the scene are changed in place, so there is nothing to compare.
  @override
  bool shouldRepaint(PlatePainter oldDelegate) => true;
}
