import 'dart:math' as math;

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

/// What all of the options take up, so that their pictures are all of the same size.
class CornerExtent {
  const CornerExtent._(this.points, this.bounds);

  static CornerExtent? of(Iterable<JointOption> options) {
    final points = [
      for (final o in options)
        for (final b in o.bodies) ...meshExtentPoints(b.mesh),
    ];
    final bounds = boundsOfPoints(points);
    return bounds == null ? null : CornerExtent._(points, bounds);
  }

  final List<vm.Vector3> points;
  final MeshBounds bounds;

  /// [camera] is turned already; it is moved and set so that every point is in sight, in the middle, as large as [size] allows.
  void frame(OrbitCamera camera, Size size) {
    final center = bounds.center;
    var left = double.infinity, right = -double.infinity, low = double.infinity, high = -double.infinity;
    for (final p in points) {
      final d = p - center, x = d.dot(camera.right), y = d.dot(camera.up);
      left = math.min(left, x);
      right = math.max(right, x);
      low = math.min(low, y);
      high = math.max(high, y);
    }
    camera
      ..setZoomBoundsForRadius(bounds.boundingSphereRadius, center: center)
      ..setTarget(center + camera.right * ((left + right) / 2) + camera.up * ((low + high) / 2))
      ..isPerspective = false
      ..distance = bounds.boundingSphereRadius * 4
      ..halfHeight = 1.06 * math.max((high - low) / 2, (right - left) / 2 * size.height / size.width);
  }
}

const List<Color> _colours = [Color(0xFFE09A3C), Color(0xFF6F9BC8), Color(0xFF8DB36B), Color(0xFFB583C2), Color(0xFFC7B24E), Color(0xFF72B5AE)];

/// The colour that [member] has in the pictures of a corner of [members].
Color cornerColour(List<String> members, String member) => _colours[math.max(0, members.indexOf(member)) % _colours.length];

/// One way to make a corner, drawn by the renderer of the 3D view, from the side the user looks from.
class CornerPicture extends StatefulWidget {
  const CornerPicture({super.key, required this.option, required this.extent, required this.view, required this.colourOf});

  final JointOption option;
  final CornerExtent? extent;

  /// Null: from the usual corner.
  final ViewCubeBasis? view;

  /// The colour of a member, by the id of the piece: the same in every picture.
  final Color Function(String piece) colourOf;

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
      final colour = widget.colourOf(body.memberId.split('_').first);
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
    final scene = _scene, extent = widget.extent;
    if (_noScene || widget.option.bodies.isEmpty) {
      return Center(child: Icon(_noScene ? Icons.image_not_supported_outlined : Icons.block, color: Theme.of(context).colorScheme.outline));
    }
    if (scene == null || extent == null) return const SizedBox.expand();
    return RepaintBoundary(child: CustomPaint(size: Size.infinite, painter: _CornerPainter(scene, extent, widget.view, _edges, widget.option)));
  }
}

class _CornerPainter extends CustomPainter {
  _CornerPainter(this.scene, this.extent, this.view, this.edges, this.option);

  final Scene scene;
  final CornerExtent extent;
  final ViewCubeBasis? view;
  final List<LineSegmentsGeometry> edges;
  final JointOption option;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final camera = OrbitCamera();
    if (view case final view?) camera.orientation = OrbitCamera.orientationLookingFrom(view.back, vm.Vector3.zero(), view.up);
    extent.frame(camera, size);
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
      old.scene != scene || old.view != view || old.extent != extent || old.option != option;
}
