import 'package:flutter_scene/scene.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../mesh_viewer/mesh_viewer_render.dart' show applySceneLighting, ensureSceneResourcesLoaded;
import '../viewport3d/edge_batching.dart' show edgePositions;
import '../viewport3d/mesh_geometry.dart';
import '../viewport3d/orbit_camera.dart';
import '../viewport3d/scene_preferences.dart';
import '../viewport3d/view_cube.dart' show ViewCubeBasis;
import 'fabrication_state.dart';

/// All of [options] fits in it, so that their pictures are all of the same size.
MeshBounds? boundsOfOptions(Iterable<JointOption> options) => boundsOfPoints([
      for (final o in options)
        for (final b in o.bodies) ...meshExtentPoints(b.mesh),
    ]);

/// The colours of the members at a corner, in the order they come.
const List<int> _colours = [0xFFE09A3C, 0xFF6F9BC8, 0xFF8DB36B, 0xFFB583C2, 0xFFC7B24E, 0xFF72B5AE];

/// One way to make a corner, drawn by the renderer of the 3D view, from the side the user looks from.
class CornerPicture extends StatefulWidget {
  const CornerPicture({super.key, required this.option, required this.bounds, required this.view, required this.members});

  final JointOption option;
  final MeshBounds? bounds;

  /// Null: from the usual corner.
  final ViewCubeBasis? view;

  /// The members at the corner: which has which colour, the same in every picture.
  final List<String> members;

  @override
  State<CornerPicture> createState() => _CornerPictureState();
}

class _CornerPictureState extends State<CornerPicture> {
  Scene? _scene;
  bool _noScene = false;
  final List<Node> _nodes = [];
  final List<LineSegmentsGeometry> _edges = [];

  @override
  void initState() {
    super.initState();
    ensureSceneResourcesLoaded().then((_) {
      if (!mounted) return;
      setState(() {
        final scene = _scene = Scene()
          // As the app's other views: see `part_viewport.dart`.
          ..reversedDepth = false
          ..debugCheckCoplanarOverlaps = false;
        applySceneLighting(scene, ScenePreferences.defaultLightIntensity);
        _fill();
      });
    }).catchError((Object _) {
      if (mounted) setState(() => _noScene = true);
    });
  }

  @override
  void didUpdateWidget(CornerPicture old) {
    super.didUpdateWidget(old);
    if (_scene != null && !sameJson(old.option.json['bodies'], widget.option.json['bodies'])) _fill();
  }

  void _fill() {
    final scene = _scene!;
    _nodes.forEach(scene.remove);
    _nodes.clear();
    _edges.clear();
    for (final body in widget.option.bodies) {
      if (body.mesh.vertices.isEmpty) continue;
      // The second piece of a member cut in two is `<id>_2`.
      final at = widget.members.indexOf(body.memberId.split('_').first);
      final colour = Color(_colours[(at < 0 ? 0 : at) % _colours.length]);
      final material = PhysicallyBasedMaterial()
        ..baseColorFactor = vm.Vector4(colour.r, colour.g, colour.b, 1)
        ..roughnessFactor = 0.6
        ..metallicFactor = 0;
      final edges = buildBatchedEdgesGeometry(edgePositions(body.mesh.edges));
      _edges.add(edges);
      for (final node in [
        Node(mesh: Mesh(geometryFromMesh(body.mesh), material)),
        buildBatchedEdgesNode(edges, color: vm.Vector4(0.1, 0.1, 0.12, 1)),
      ]) {
        scene.add(node);
        _nodes.add(node);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scene = _scene, bounds = widget.bounds;
    if (_noScene || widget.option.bodies.isEmpty) {
      return Center(child: Icon(_noScene ? Icons.image_not_supported_outlined : Icons.block, color: Theme.of(context).colorScheme.outline));
    }
    if (scene == null || bounds == null) return const SizedBox.expand();
    return RepaintBoundary(child: CustomPaint(size: Size.infinite, painter: _CornerPainter(scene, bounds, widget.view, _edges, widget.option)));
  }
}

class _CornerPainter extends CustomPainter {
  _CornerPainter(this.scene, this.bounds, this.view, this.edges, this.option);

  final Scene scene;
  final MeshBounds bounds;
  final ViewCubeBasis? view;
  final List<LineSegmentsGeometry> edges;
  final JointOption option;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final radius = bounds.boundingSphereRadius;
    final camera = OrbitCamera()
      ..setZoomBoundsForRadius(radius, center: bounds.center)
      ..setTarget(bounds.center);
    if (view case final view?) camera.orientation = OrbitCamera.orientationLookingFrom(view.back, vm.Vector3.zero(), view.up);
    camera.frameRadius(radius * 0.8, size);
    // One and a half pixels wide.
    for (final e in edges) {
      e.width = 1.5 * 2 * camera.halfHeight / size.height;
    }
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    scene.render(camera.cameraFor(size), canvas, viewport: Offset.zero & size);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CornerPainter old) =>
      old.scene != scene || old.view != view || old.bounds.center != bounds.center || old.bounds.boundingSphereRadius != bounds.boundingSphereRadius || old.option != option;
}
