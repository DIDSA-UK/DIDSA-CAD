/// The printer's plate with the parts on it. The sums are in `plate_geometry.dart`; the state is the controller's.
///
/// The plate itself is drawn flat on the canvas, under the 3D parts: the camera never goes below it, so nothing on the plate can be hidden
/// by it. That keeps its thin lines sharp, and it still shows on a device without 3D.
library;

import 'package:flutter/gestures.dart';
import 'package:flutter_scene/scene.dart' hide Material;
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../mesh_viewer/mesh_data.dart';
import '../mesh_viewer/mesh_viewer_render.dart';
import '../viewport3d/controls_preferences.dart';
import '../viewport3d/gpu_unavailable.dart';
import '../viewport3d/mouse_navigation.dart';
import '../viewport3d/scene_preferences.dart';
import '../viewport3d/view_preferences.dart' show vector4FromHex;
import 'plate_geometry.dart';
import 'slicer_api.dart';
import 'slicer_part.dart';

/// The plate's colours. Dark in every home style, as in the app's other 3D views.
const Color _background = Color(0xFF1B2128);
const Color _plate = Color(0xFF2C333D);
const Color _gridLine = Color(0xFF414B57);
const Color _edge = Color(0xFF3AA7DC);
const Color _keepClear = Color(0xFFD9534F);
const Color _label = Color(0xFFC3CCD5);
const String _partHex = '#BFC1BC';

class PlateView extends StatefulWidget {
  const PlateView({super.key, required this.printer, required this.parts});

  final PrinterDetails printer;

  /// Drawn where each part's matrix puts it.
  final List<PlatePart> parts;

  @override
  State<PlateView> createState() => PlateViewState();
}

class PlateViewState extends State<PlateView> {
  final PlateCamera _camera = PlateCamera();
  final Map<int, Offset> _touches = {};
  final MiddleDoubleClickDetector _middleDoubleClick = MiddleDoubleClickDetector();

  Scene? _scene;
  String? _gpuUnavailable;

  /// Each part's own node, by part id, with the mesh it was built from.
  final Map<int, ({Node node, DecodedMesh mesh})> _nodes = {};
  Size _size = Size.zero;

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
    if (oldWidget.printer.id != widget.printer.id) {
      _bounds = PlateBounds.of(widget.printer.outline);
      _grid = plateGrid(widget.printer.outline);
      _moved = false;
      _frame();
    }
    _syncParts();
  }

  /// Makes the scene match [PlateView.parts]. Moving a part only moves its node: its shape is not built again.
  void _syncParts() {
    final scene = _scene;
    if (scene == null) return;
    for (final id in _nodes.keys.toList()) {
      final part = widget.parts.where((p) => p.id == id).firstOrNull;
      if (part == null || !identical(part.model.mesh, _nodes[id]!.mesh)) scene.remove(_nodes.remove(id)!.node);
    }
    for (final part in widget.parts) {
      final known = _nodes[part.id];
      if (known != null) {
        known.node.localTransform = part.matrix.clone();
        continue;
      }
      final material = PhysicallyBasedMaterial()
        ..baseColorFactor = vector4FromHex(_partHex)
        ..roughnessFactor = 0.7
        ..metallicFactor = 0
        ..doubleSided = true;
      final node = Node(name: 'part-${part.id}', localTransform: part.matrix.clone());
      for (final piece in buildMeshViewerNodes(part.model.mesh, [material])) {
        node.add(piece);
      }
      scene.add(node);
      _nodes[part.id] = (node: node, mesh: part.model.mesh);
    }
  }

  void _frame({bool fromFront = false}) {
    if (!_size.isEmpty) _camera.showPlate(_bounds, widget.printer.heightMm, _size, fromFront: fromFront);
  }

  /// Shows the whole plate from the front again.
  void fit() => setState(() {
        _moved = false;
        _frame(fromFront: true);
      });

  void _down(PointerDownEvent event) {
    if (_middleDoubleClick.registerPress(event)) return fit();
    if (event.kind != PointerDeviceKind.mouse) _touches[event.pointer] = event.localPosition;
  }

  void _move(PointerMoveEvent event) {
    if (event.kind == PointerDeviceKind.mouse) {
      final action = mouseNavActionForEvent(event) ?? (event.buttons & kPrimaryMouseButton != 0 ? MouseNavAction.orbit : null);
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

  void _up(PointerEvent event) => _touches.remove(event.pointer);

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
                  ),
                ),
              ),
            ),
            if (_gpuUnavailable case final error?)
              Align(alignment: Alignment.bottomCenter, child: IgnorePointer(child: SizedBox(height: 64, child: gpuUnavailableMessage(context, error)))),
          ],
        );
      },
    );
  }
}

class PlatePainter extends CustomPainter {
  const PlatePainter({
    required this.camera,
    required this.scene,
    required this.printer,
    required this.bounds,
    required this.grid,
    required this.showHeightLimit,
  });

  final PlateCamera camera;
  final Scene? scene;
  final PrinterDetails printer;
  final PlateBounds bounds;
  final List<PlateLine> grid;
  final bool showHeightLimit;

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

    scene?.render(camera.orbit.cameraFor(size), canvas, viewport: Offset.zero & size);

    if (showHeightLimit) {
      final faint = _stroke(_edge.withValues(alpha: 0.45), 1);
      final points = printer.outline;
      final every = (points.length / 8).ceil(); // a round plate has dozens of corners: a few uprights are enough
      for (var i = 0; i < points.length; i++) {
        line(at(points[i], printer.heightMm), at(points[(i + 1) % points.length], printer.heightMm), faint);
        if (i % every == 0) line(at(points[i]), at(points[i], printer.heightMm), faint);
      }
    }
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
