import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_scene/scene.dart';
// See [AlwaysOnTopMaterial]'s own doc comment for why this internal shim
// path, not `package:flutter_gpu/gpu.dart` (a different, incompatible type
// under static analysis) or `package:flutter_scene/gpu.dart` (the
// package's curated public surface, which doesn't expose RenderPass/
// TransientWriter/CullMode at all).
// ignore: implementation_imports
import 'package:flutter_scene/src/gpu/gpu.dart' as gpu;
import 'package:vector_math/vector_math.dart' as vm;

import '../api/document_api_client.dart';
import 'view_preferences.dart' show ViewPreferences, vector4FromHex;

/// [UnlitMaterial] that always wins the depth test, regardless of what's
/// already in the depth buffer or which GPU is rendering - see
/// `sketch_geometry_3d.dart`'s `materialFor` (inside `buildSketchGeometryNode`)
/// for the original story of why this exists: sketch entities, their hover/
/// selection highlights, and draw-time indicators for the actively-edited
/// Sketch must stay visible even when a Body is drawn in front of them,
/// since the user is editing that Sketch and it shouldn't be obscured by
/// geometry that's merely visible-but-secondary during the edit. Shared here
/// (rather than duplicated per call site) so [buildMeshEdgesNode]/
/// [buildVertexMarkersNode] (Body *and* Sketch highlight rendering) and
/// `buildDrawIndicatorsNode`/`buildSketchGeometryNode` (`sketch_geometry_3d.dart`,
/// committed Sketch geometry and its indicators) all draw with the exact
/// same override.
///
///  * The depth *test* [Material.bind] would otherwise leave in place
///    (`gpu.CompareFunction.always` instead) - guarantees every primitive
///    using this material draws regardless of what's already in the depth
///    buffer, with no dependency on any particular GPU's depth-test behavior
///    for translucent draws.
///  * The cull-mode decision (`!doubleSided || !isOpaque()` - double-sided
///    is only ever honored while [AlphaMode.opaque], never for
///    [AlphaMode.blend]) back open (`gpu.CullMode.none` instead) - a Point/
///    vertex marker's own round-cap disk otherwise gets silently culled
///    again under [AlphaMode.blend].
///
/// Both are safe to force per-primitive like this: [Material.bind] runs
/// immediately before every primitive's own draw call.
class AlwaysOnTopMaterial extends UnlitMaterial {
  @override
  void bind(gpu.RenderPass pass, TransientWriter transientsBuffer, Lighting lighting) {
    super.bind(pass, transientsBuffer, lighting);
    pass.setDepthCompareOperation(gpu.CompareFunction.always);
    pass.setCullMode(gpu.CullMode.none);
  }
}

/// Bug fix ("Select Other" long-press preview: the same wrong visual effect
/// regardless of entity kind, described on-device as "a near face hides and
/// internal faces are visible"): closes [AlwaysOnTopMaterial]'s own leak.
/// `flutter_scene`'s `SceneEncoder` sets the RenderPass's depth-compare
/// operation to `lessEqual` exactly once, at the start of each frame's
/// opaque phase (`scene_encoder.dart`'s own constructor) - nothing in the
/// package ever resets it again afterward, and `SceneEncoder.flush()`
/// re-sorts every opaque draw by (pipeline, depth) and every translucent
/// draw back-to-front, so a Scene-node's *insertion* order (e.g. "add the
/// hover node last") never guarantees it is drawn last in the actual GPU
/// command stream. So the instant one [AlwaysOnTopMaterial] primitive draws
/// (`setDepthCompareOperation(always)`), depth testing is left disabled for
/// every remaining draw in that frame - including ordinary Body/assembly-
/// instance faces, since neither `UnlitMaterial.bind()` nor the third-party
/// `PhysicallyBasedMaterial.bind()` ever reassert it themselves. This was
/// already diagnosed once before in this codebase for a different call site
/// (`part_viewport.dart`'s `_syncSelectedEntityNodes`, reverted rather than
/// ship the real, broader fix unverified) - this class *is* that broader
/// fix: since every primitive's own `bind()` already runs immediately
/// before its own draw call, having every OTHER material used in this
/// Scene reassert the normal comparison here makes an `AlwaysOnTopMaterial`
/// primitive's leak self-heal on the very next primitive drawn afterward,
/// regardless of Scene draw order, containing the corruption to exactly
/// that one always-on-top primitive's own draw and nothing else. Use this
/// (or [NormalDepthPhysicallyBasedMaterial]) in place of the bare
/// `UnlitMaterial`/`PhysicallyBasedMaterial` constructor for every material
/// this Scene builds that does *not* itself want always-on-top treatment.
class NormalDepthUnlitMaterial extends UnlitMaterial {
  @override
  void bind(gpu.RenderPass pass, TransientWriter transientsBuffer, Lighting lighting) {
    super.bind(pass, transientsBuffer, lighting);
    pass.setDepthCompareOperation(gpu.CompareFunction.lessEqual);
  }
}

/// [NormalDepthUnlitMaterial]'s `PhysicallyBasedMaterial` sibling - see that
/// class's own doc comment. Needed separately since `PhysicallyBasedMaterial`
/// (the third-party class every Body/assembly-instance mesh in this Scene
/// renders with) is not a subclass of `UnlitMaterial`.
class NormalDepthPhysicallyBasedMaterial extends PhysicallyBasedMaterial {
  @override
  void bind(gpu.RenderPass pass, TransientWriter transientsBuffer, Lighting lighting) {
    super.bind(pass, transientsBuffer, lighting);
    pass.setDepthCompareOperation(gpu.CompareFunction.lessEqual);
  }
}

/// **Currently unused by the Part Modeller** (`part_viewport.dart` no longer
/// calls this - see its `_syncMeshNode`/edge-sync doc comments) - on-device
/// follow-up testing (2026-07-21, same day this was added) found it was
/// applied too broadly. It was built from a labeled-reference-STEP-file
/// test that only exercised an *imported* Body; applying the resulting
/// correction "uniformly regardless of Body source" turned out to be wrong
/// for Extrude/Revolve/Sweep - a controlled test (fresh Boss along +Z)
/// showed `hitTestBodies`/`boundsOfBodies` (both read `body.mesh` raw,
/// never went through this function) land exactly where expected, while
/// this correction shifted only the *visible* mesh to the opposite side -
/// tapping the visible geometry hit nothing, and the real hit-test
/// highlights appeared over empty space instead. No on-device report ever
/// flagged Extrude/Revolve/Sweep rendering mirrored before this function
/// was introduced, which points at Import specifically, not every Body
/// source. Left defined (not deleted) since Import may still need a
/// correctly source-scoped version of this - the backend's own
/// `BodyMeshResponse.source` is only `"placeholder"`/`"computed"` today,
/// so re-applying this correctly first needs a real way to tell an
/// Import-produced Body apart from any other kind.
///
/// Original rationale, still accurate for *what this function does*, just
/// not *where it should be applied*: corrects a real, confirmed
/// rendering-pipeline bug - a Body's geometry can render with world Z
/// reflected relative to its true, stored coordinates - proven by importing
/// a labeled reference STEP file (three arrows along +X/+Y/+Z) and
/// comparing its known tip coordinates against where they actually appeared
/// on screen at a known, fixed camera pose, then independently confirmed by
/// round-tripping that same file through import -> in-memory OCCT shape ->
/// export and finding the stored/exported geometry byte-identical to the
/// original (so the backend/OCCT/export path is provably innocent - see
/// docs/status.md's own investigation notes).
///
/// Negates Z only (`(x, y, z) -> (x, y, -z)`) on every position-like field
/// ([MeshDto.vertices]/[MeshDto.normals]/[MeshDto.edges]/
/// [MeshDto.topologyVertices]) - the one axis identified. Deliberately
/// leaves [MeshDto.triangleIndices] (and the id lists) untouched - a
/// single-axis negation reverses each triangle's winding relative to its
/// stored index order, but nothing here depends on winding for visibility:
/// every confirmed Body already renders `doubleSided` (see
/// `part_viewport.dart`'s `_syncMeshNode`), so there is no back-face culling
/// for a reversed winding to break. Applied identically to both the
/// filled-faces mesh and the edge polylines built from the same [MeshDto],
/// so the two stay visually coincident.
MeshDto renderMirrorCorrectedMesh(MeshDto mesh) {
  List<List<double>> negateZTriples(List<List<double>> triples) => [
        for (final t in triples) [t[0], t[1], -t[2]],
      ];

  List<double> negateZFlat(List<double> flat) => [
        for (var i = 0; i + 2 < flat.length; i += 3) ...[flat[i], flat[i + 1], -flat[i + 2]],
      ];

  return MeshDto(
    vertices: negateZTriples(mesh.vertices),
    normals: negateZTriples(mesh.normals),
    triangleIndices: mesh.triangleIndices,
    edges: negateZFlat(mesh.edges),
    faceIds: mesh.faceIds,
    edgeIds: mesh.edgeIds,
    topologyVertices: negateZTriples(mesh.topologyVertices),
    topologyVertexIds: mesh.topologyVertexIds,
    faceEdgeIds: mesh.faceEdgeIds,
    edgeKinds: mesh.edgeKinds,
  );
}

/// Floats per vertex in flutter_scene 0.24's unskinned layout (72 bytes):
/// position 3, normal 3, UV0 2, UV1 2, colour 4, tangent 4.
/// `UnskinnedGeometry.uploadVertexData` throws on any other size.
const int kVertexFloats = 18;

/// Bytes per vertex in the layout above.
const int kVertexBytes = kVertexFloats * 4;

/// Writes vertex number [vertex] into [out] in the 18-float layout. UV1 is
/// 0, 0, colour is [r], [g], [b], [a] (opaque white unless a caller sets it; body materials multiply the vertex
/// colour in) and tangent is 0, 0, 0, 0: the values
/// flutter_scene's own `MeshGeometry.fromArrays` uses when they are absent
/// (`interleaved_layout.dart`).
void writeUnskinnedVertex(
  Float32List out,
  int vertex, {
  required double px,
  required double py,
  required double pz,
  required double nx,
  required double ny,
  required double nz,
  double u = 0,
  double v = 0,
  double r = 1,
  double g = 1,
  double b = 1,
  double a = 1,
}) {
  final base = vertex * kVertexFloats;
  out[base] = px;
  out[base + 1] = py;
  out[base + 2] = pz;
  out[base + 3] = nx;
  out[base + 4] = ny;
  out[base + 5] = nz;
  out[base + 6] = u;
  out[base + 7] = v;
  out[base + 8] = 0; // u1
  out[base + 9] = 0; // v1
  out[base + 10] = r;
  out[base + 11] = g;
  out[base + 12] = b;
  out[base + 13] = a;
  out[base + 14] = 0; // tangent x
  out[base + 15] = 0; // tangent y
  out[base + 16] = 0; // tangent z
  out[base + 17] = 0; // tangent w
}

/// Holds the pure, GPU-independent vertex/index buffers `flutter_scene`
/// expects for an [UnskinnedGeometry] - kept separate from
/// [geometryFromMesh] so this data-layout logic can be unit-tested without a
/// real GPU/Impeller context (see [geometryFromMesh] for why the rest can't
/// be).
///
/// Bug fix (on-device feedback: a complex curved Body - e.g. several
/// concentric swept/revolved bands plus internal ribs - rendered as a
/// garbled, self-intersecting mess in the 3D viewport, while the exact same
/// tessellation exported to glTF and opened in an external mesh viewer
/// looked correct): indices used to always be 16-bit (`Uint16List`,
/// wrapping mod 65536 past that many vertices - trivially reachable for a
/// flat-shaded triangle-soup mesh, where every triangle owns 3 fresh,
/// unshared vertices, so as few as ~21,845 triangles is enough, and
/// [meshBuffersFromMesh]'s own `doubleSidedWinding` halves that budget
/// again for any translucent Body), silently corrupting exactly this kind
/// of dense mesh's geometry client-side while the backend's own mesh data
/// (and so every export format, which reuses it unmodified - see
/// `backend/app/document/mesh_export.py`) stayed fully correct throughout.
/// The old doc comment here reasoned this couldn't be fixed - "flutter_scene
/// 0.18.1 doesn't expose its `IndexType` enum publicly to select 32-bit
/// indices anyway" - true only of the package's curated public surface
/// (`package:flutter_scene/gpu.dart`); the internal shim this file already
/// imports for [AlwaysOnTopMaterial] (`package:flutter_scene/src/gpu/gpu.dart`,
/// re-exporting `package:flutter_gpu` verbatim on native) does define
/// `gpu.IndexType.int32`, so [indexData] is now built as a `Uint32List`
/// and passed through with that index type (see [geometryFromMesh]) instead.
class MeshBuffers {
  final Float32List vertexData;
  final int vertexCount;
  final ByteData indexData;

  const MeshBuffers({
    required this.vertexData,
    required this.vertexCount,
    required this.indexData,
  });
}

/// Vertex colour (red, green and blue) of the inside copy of a see-through body's triangles. Looking through the near
/// wall of a see-through body you see the far wall's inside copy, whose flipped normal points back at you, so the
/// lighting treats it as a lit surface. Darkening that copy makes it read as the inside. 0.55 is a first guess to be
/// tuned on a device; a shading cue only, not real light blocking: faces that genuinely face you through the near wall
/// (the walls of a hole, say) are outside copies and stay lit.
const double kSeeThroughInteriorShade = 0.55;

/// The shade [meshBuffersFromMesh] gives the inside copy when its caller does not say: [kSeeThroughInteriorShade], or
/// 1 (no darkening) when [ViewPreferences.darkenSeeThroughInterior] is off.
double seeThroughInteriorShade() => ViewPreferences.darkenSeeThroughInterior ? kSeeThroughInteriorShade : 1.0;

/// Builds the vertex/index buffers for a backend [MeshDto] in the same
/// vertex layout `flutter_scene`'s own geometry types use (position, normal,
/// uv, color - 12 floats/vertex before flutter_scene 0.24; now the
/// 18-float [kVertexFloats] layout), so it works with `flutter_scene`'s
/// default/built-in materials with no custom shader.
///
/// [mesh.vertices] and [mesh.normals] are already a flat triangle-soup (see
/// backend/app/document/mesh.py - every triangle owns its own 3 vertices, no
/// sharing across triangles), so there is no further de-duplication to do
/// here; uv is unused by [UnlitMaterial] without a texture and is left at
/// (0, 0), and color is left fully opaque white so [UnlitMaterial]'s
/// `baseColorFactor` alone controls the rendered color.
///
/// [doubleSidedWinding]: face-culling bug fix - `flutter_scene`'s
/// `Material.bind()` always back-face-culls a translucent (`AlphaMode.blend`)
/// material's geometry regardless of `Material.doubleSided` (the same
/// `cullBackFace = !doubleSided || !isOpaque()` quirk documented on
/// `reference_planes.dart`'s `doubleSidedQuadBuffers`, and worked around for
/// ad-hoc highlight triangles by [triangleHighlightBuffers] below) - a body
/// rendered at `bodyOpacity < 1.0` (e.g. the sketcher's Orbit View, or the
/// main viewport's own Body Transparency slider) hit this for real: whole
/// back-facing triangles of the solid vanished instead of just fading, since
/// `doubleSided: true` alone is not enough once the material is translucent.
/// Set true to emit a second, reverse-wound copy of every triangle (with
/// flipped normals, so lighting/shading still reads correctly from either
/// side) - the same fix, applied to real mesh geometry instead of a simple
/// quad or ad-hoc triangle list. Doubles [MeshBuffers.vertexCount] - no
/// longer a 65535-vertex 16-bit-index concern now that indices are 32-bit
/// (see [MeshBuffers]'s own doc comment), just twice the GPU buffer size.
MeshBuffers meshBuffersFromMesh(MeshDto mesh, {bool doubleSidedWinding = false, double? interiorShade}) {
  final shade = interiorShade ?? seeThroughInteriorShade();
  final vertexCount = mesh.vertices.length;
  final copies = doubleSidedWinding ? 2 : 1;
  final vertexData = Float32List(vertexCount * kVertexFloats * copies);

  void writeVertexCopy(int copyIndex, double normalSign, double colour) {
    final vertexOffset = copyIndex * vertexCount;
    for (var i = 0; i < vertexCount; i++) {
      final position = mesh.vertices[i];
      final normal = mesh.normals[i];
      writeUnskinnedVertex(
        vertexData,
        vertexOffset + i,
        px: position[0],
        py: position[1],
        pz: position[2],
        nx: normal[0] * normalSign,
        ny: normal[1] * normalSign,
        nz: normal[2] * normalSign,
        r: colour,
        g: colour,
        b: colour,
      );
    }
  }

  writeVertexCopy(0, 1.0, 1.0);
  // The inside copy is darkened by [shade] (see [kSeeThroughInteriorShade]); alpha stays 1.
  if (doubleSidedWinding) writeVertexCopy(1, -1.0, shade);

  final triangleCount = mesh.triangleIndices.length;
  final indexCount = triangleCount * 3 * copies;
  final indices = Uint32List(indexCount);
  var i = 0;
  for (final triangle in mesh.triangleIndices) {
    // flutter_scene 0.23 flipped the front-face winding (docs/flutter-scene-0.24-and-stable-plan.md,
    // Phase 2 step 6): 2nd and 3rd index swapped so the same copy is drawn as before.
    indices[i++] = triangle[0];
    indices[i++] = triangle[2];
    indices[i++] = triangle[1];
  }
  if (doubleSidedWinding) {
    for (final triangle in mesh.triangleIndices) {
      // Reversed winding (so it's front-facing when viewed from the
      // opposite side), referencing the second, normal-flipped vertex copy.
      indices[i++] = vertexCount + triangle[0];
      indices[i++] = vertexCount + triangle[1];
      indices[i++] = vertexCount + triangle[2];
    }
  }

  return MeshBuffers(
    vertexData: vertexData,
    vertexCount: vertexCount * copies,
    indexData: ByteData.sublistView(indices),
  );
}

/// Converts a backend [MeshDto] into a `flutter_scene` [UnskinnedGeometry].
///
/// This calls [UnskinnedGeometry.uploadVertexData], which internally calls
/// into `flutter_scene`'s GPU shim to allocate a device buffer - a real
/// GPU/Impeller context is needed for that, so unlike [meshBuffersFromMesh]
/// this function cannot be exercised in a headless `flutter test` run.
UnskinnedGeometry geometryFromMesh(MeshDto mesh, {bool doubleSidedWinding = false, double? interiorShade}) {
  final buffers = meshBuffersFromMesh(mesh, doubleSidedWinding: doubleSidedWinding, interiorShade: interiorShade);
  final geometry = UnskinnedGeometry();
  geometry.uploadVertexData(
    ByteData.sublistView(buffers.vertexData),
    buffers.vertexCount,
    buffers.indexData,
    indexType: gpu.IndexType.int32,
  );
  return geometry;
}

/// The axis-aligned bounding box centre and bounding-sphere radius of
/// [mesh]'s vertices - used to re-center the orbit camera's target on the
/// actual geometry rather than the world origin (see [OrbitCamera.setTarget])
/// and to scale its zoom bounds to the geometry's actual size (see
/// [OrbitCamera.setZoomBoundsForRadius]). The current placeholder mesh (see
/// backend/app/document/router.py) is a `BRepPrimAPI_MakeBox(10, 10, 10)`,
/// which OCCT spans from (0,0,0) to (10,10,10) rather than centering it at
/// the origin, so this - and any future mesh's bounds - has to be computed
/// from the real vertex data rather than assumed to be centred on (0,0,0).
///
/// The bounding centre (not the vertex-position average) is used so a
/// lopsided triangle distribution (e.g. a fine mesh on one face, coarse on
/// another) doesn't pull the orbit target off the geometry's visual middle.
class MeshBounds {
  final vm.Vector3 center;
  final double boundingSphereRadius;

  const MeshBounds({required this.center, required this.boundingSphereRadius});
}

/// Every point that gives [mesh] its extent: its triangle vertices plus its
/// edge polyline points. Bug fix (bug report: "zoom locked" after sketching a
/// small circle on a plane at a helix's start): a Curve feature's Body (a
/// helix, an intersection curve) is edges only, no triangles, so counting
/// [MeshDto.vertices] alone made it zero-sized - the camera's zoom-out limit
/// then came from the tiny sketch circle alone.
Iterable<vm.Vector3> meshExtentPoints(MeshDto mesh) sync* {
  for (final vertex in mesh.vertices) {
    yield vm.Vector3(vertex[0], vertex[1], vertex[2]);
  }
  final edges = mesh.edges;
  for (var i = 0; i + 2 < edges.length; i += 3) {
    yield vm.Vector3(edges[i], edges[i + 1], edges[i + 2]);
  }
}

/// Returns `null` for an empty mesh (no vertices or edges) - callers fall
/// back to the origin/fixed zoom bounds in that case, per [OrbitCamera].
MeshBounds? boundsOfMesh(MeshDto mesh) => boundsOfPoints(meshExtentPoints(mesh));

/// Prompt A3: [boundsOfMesh] extended across every Body (Prompt A1's
/// `/mesh` array) - the true AABB of every Body's points combined, not an
/// approximation from unioning each Body's own bounding sphere. Returns
/// `null` only when every Body is empty (or [bodies] itself is), same
/// null-when-empty contract as [boundsOfMesh].
MeshBounds? boundsOfBodies(List<BodyMeshDto> bodies) =>
    boundsOfPoints(bodies.expand((body) => meshExtentPoints(body.mesh)));

/// On-device feedback ("zoom level is clamped in the 3d sketcher... user
/// cannot see a sketch above a certain size"): the same AABB-based
/// [MeshBounds] [boundsOfBodies] derives from a Body's mesh vertices, but
/// over a plain [vm.Vector3] point cloud instead - lets
/// `PartViewport._syncZoomBounds` fold a Sketch's own drawn (already
/// world-projected, see `sketch_geometry_3d.dart`'s `SketchGeometry3D.points`)
/// geometry extent into [OrbitCamera.setZoomBoundsForRadius], the same way
/// `SketchViewport.zoomToFit` already sizes the flat 2D canvas's own zoom
/// to whatever the Sketch actually contains rather than a fixed default.
/// Returns `null` for an empty [points], same null-when-empty contract as
/// [boundsOfMesh]/[boundsOfBodies].
MeshBounds? boundsOfPoints(Iterable<vm.Vector3> points) {
  vm.Vector3? min;
  vm.Vector3? max;
  for (final p in points) {
    min = min == null
        ? p
        : vm.Vector3(math.min(min.x, p.x), math.min(min.y, p.y), math.min(min.z, p.z));
    max = max == null
        ? p
        : vm.Vector3(math.max(max.x, p.x), math.max(max.y, p.y), math.max(max.z, p.z));
  }
  if (min == null || max == null) return null;
  return MeshBounds(
    center: (min + max) * 0.5,
    boundingSphereRadius: (max - min).length * 0.5,
  );
}

/// Line width (screen pixels, per [PolylineGeometry]'s default
/// `widthMode`) for both edge-rendering modes - Stage 19a Item 3 narrowed
/// this from the original `2.0` towards a more typical CAD wireframe
/// weight, then on-device feedback ("increase line thickness for edges
/// slightly") nudged it back up a bit from that `1.1`.
const double kEdgeStrokeWidth = 1.4;

/// C3: how far (world units) [biasSegmentsTowardCamera] pushes each edge
/// point towards the camera - the closest available substitute for a real
/// GPU depth bias in `shadedWithEdges` mode, used to stop edges
/// z-fighting/flickering against the filled faces underneath them at
/// glancing viewing angles.
///
/// Three fixes for this were evaluated, in the order the project brief
/// prefers:
///  1. Render edges in a separate always-on-top pass with depth test/write
///     disabled - the standard, fully robust CAD technique. Not
///     achievable: flutter_scene 0.18.1's public API is just
///     `Scene.add(Node)` into one implicitly depth-tested pass - no
///     per-material depth-test/depth-write toggle and no way to declare a
///     second, later render pass. (This was already established by this
///     file's previous fix - see the removed `nudgeSegmentsOutward`/
///     `meshEdgeNudgeAmount`, written when this was first confirmed
///     against the real package - so it was not re-investigated here.)
///  2. **Chosen**: push each edge vertex a small amount towards the
///     camera, approximating a per-pixel NDC/clip-space depth bias in
///     world space. Implemented as [biasSegmentsTowardCamera] below.
///  3. Enlarge the offset only on segments nearly parallel to their
///     face's normal - needs a per-edge-segment "which face(s) is this
///     edge part of" lookup, which the client doesn't have (`MeshDto`
///     carries `faceIds`/`edgeIds` as two independent dense id lists with
///     no adjacency between them) - would require backend changes to
///     `mesh.py`, out of C3's client-only scope, so not attempted.
///
/// The fix that shipped first pushed every point directly away from the
/// mesh's bounding-sphere **center** - at a glancing angle, "away from
/// center" and "towards the camera" can be nearly perpendicular, so that
/// push barely increased depth-buffer separation for exactly the edges
/// the bug report was about. [biasSegmentsTowardCamera] fixes the
/// direction: it pushes towards the *camera position* instead, recomputed
/// per vertex (see its own doc comment) and re-run whenever the camera
/// moves (see `PartViewport`'s `_onPointerEnd`/`_onPointerSignal`/
/// `_doRecentre`/`animateToPlane`).
///
/// This constant's *magnitude* went through one more on-device-tested
/// iteration: it was briefly expressed as a fraction of the mesh's own
/// bounding-sphere radius (0.1%, reasoning that a fixed world-space value
/// would be imperceptible on a metre-scale part and heavy-handed on a
/// small one). That scaling caused a real regression, confirmed on a
/// non-convex (stepped/notched) part: a big part's overall bounding
/// radius says nothing about the depth of its *smaller local features* -
/// scaling off it pushed edges on a shallow step/notch by more than the
/// step's own depth, so a far wall's edges ended up biased in *front of*
/// a nearer wall and rendered through it. Edges are opaque and
/// depth-write (see [buildMeshEdgesNode]/[kEdgeStrokeWidth]'s material),
/// so an oversized bias does not just misplace the edge itself - it also
/// corrupts the depth buffer for anything else tested against it
/// afterwards (e.g. a translucent face-highlight overlay depth-tested in
/// the same frame). This constant was reset to a fixed world-space amount -
/// the same value (`0.02`) the pre-existing, already-shipped
/// `meshEdgeNudgeAmount` used, so it inherited whatever on-device tuning
/// that had - with only the *direction* changed, not the magnitude.
///
/// Bumped from `0.02` to `0.1` after a real, much bigger occlusion bug (an
/// Android MSAA offscreen-depth-resolve issue - see `PartViewport`'s
/// `antiAliasingMode = AntiAliasingMode.none`) was found and fixed
/// separately: with that fixed, the only remaining on-device symptom was
/// specific edges rendering as broken/dashed lines (not solid overlays) at
/// full body opacity - the textbook signature of borderline z-fighting,
/// not a wholesale occlusion failure. `0.02` was tuned against a scene
/// that (unknown at the time) also had the MSAA bug active, so it may
/// simply have been too small once that confound is removed.
///
/// `0.1` still wasn't enough for a curved surface's far-side silhouette
/// (a cylindrical disc's back rim, viewed at a glancing angle), which
/// prompted bumping it to `0.3` - but `0.3` turned out to be a real
/// regression of the *other* kind, caught by on-device testing against a
/// part with several thin, closely-spaced features (a serrated/comb
/// shape, and a part with a thin wall between an inner and outer
/// boundary): edges hidden behind one or two of those thin layers were
/// still incorrectly visible, only becoming correctly hidden once three
/// layers stacked up - a graduated "N layers needed" pattern that a
/// working depth test should never produce (a truly occluded edge is
/// binary: hidden or not, regardless of how many surfaces are in front of
/// it). That pattern is the signature of the bias itself being *larger
/// than the gap between layers* - biasing an edge 0.3 units towards the
/// camera happily pushes it in front of one or two thin walls/teeth
/// whose combined thickness is under 0.3, and only fails once enough of
/// them stack up to exceed it. This is the same class of regression as
/// the original stepped-part bias bug from several rounds earlier (a
/// bias too large for the *local* feature it's near, independent of the
/// object's overall size) - `0.3` was simply large enough to trigger it
/// again against different, thinner geometry.
///
/// Reverted to `0.05` - a compromise nearer the low end, since incorrectly
/// reordering real, nearby geometry (this regression) is worse than
/// residual dashing at a glancing curved silhouette (the problem `0.1`/
/// `0.3` were chasing). No single fixed bias can fully solve both: a
/// value large enough to always beat glancing-silhouette z-fighting will
/// always risk exceeding *some* real feature's thickness, however small.
/// Approach 3 from this file's evaluation above `biasSegmentsTowardCamera`
/// (scale the offset to the local geometry - e.g. only enlarging it on
/// segments nearly parallel to their own face's normal - rather than one
/// global constant) is the actual fix for wanting both at once, at the
/// cost of the backend edge/face adjacency data it needs, which does not
/// currently exist (see that evaluation's item 3).
const double kEdgeDepthBias = 0.05;

/// Parses [mesh]'s flat `[x1,y1,z1, x2,y2,z2, ...]` edge polyline data (see
/// backend/app/document/mesh.py's `_extract_edges`) into segment pairs -
/// the pure, testable counterpart to [buildMeshEdgesNode] below. Each
/// 6-float run is one polyline segment; a curved OCCT edge contributes
/// several consecutive segments, a straight one exactly one.
List<(vm.Vector3, vm.Vector3)> edgeSegmentsFromMesh(MeshDto mesh) {
  final segments = <(vm.Vector3, vm.Vector3)>[];
  for (var i = 0; i + 5 < mesh.edges.length; i += 6) {
    segments.add((
      vm.Vector3(mesh.edges[i], mesh.edges[i + 1], mesh.edges[i + 2]),
      vm.Vector3(mesh.edges[i + 3], mesh.edges[i + 4], mesh.edges[i + 5]),
    ));
  }
  return segments;
}

/// Pushes every point in [segments] towards [cameraPosition] by [amount]
/// world units - see [kEdgeDepthBias]'s doc comment for why towards-camera
/// rather than away-from-mesh-center. The towards-camera direction is
/// recomputed independently for each point (rather than one shared
/// direction for the whole mesh) so it stays reasonably accurate across a
/// mesh whose extent is a significant fraction of its distance to the
/// camera, at the same per-point cost the previous center-based version
/// already paid. A point exactly at [cameraPosition] (zero-length
/// direction - never happens in practice) is left unchanged rather than
/// divided by zero.
List<(vm.Vector3, vm.Vector3)> biasSegmentsTowardCamera(
  List<(vm.Vector3, vm.Vector3)> segments,
  vm.Vector3 cameraPosition,
  double amount,
) {
  vm.Vector3 biased(vm.Vector3 point) {
    final direction = cameraPosition - point;
    if (direction.length2 < 1e-12) return point.clone();
    return point + direction.normalized() * amount;
  }

  return [for (final segment in segments) (biased(segment.$1), biased(segment.$2))];
}

/// [biasSegmentsTowardCamera]'s triangle-mesh sibling - on-device feedback
/// ("dynamic face[s] hilight is not working"): a face highlight sits
/// exactly coincident with the Body's own surface (same triangle
/// positions, from [faceTrianglesForId]/[trianglesFromMesh]) - fine when
/// the Body itself renders opaque, but the embedded 3D sketcher's Orbit
/// View defaults Body opacity below 100% (`sketch_screen.dart`'s
/// `_orbitBodyOpacity`), which pushes the Body's own material onto
/// `AlphaMode.blend` - the exact pass [buildMeshEdgesNode]'s own doc
/// comment already documents as having an unreliable on-device depth test,
/// so the (correctly opaque) highlight underneath can get redrawn over by
/// the translucent Body's own face, even though it should be occluding
/// nothing at the *same* depth. Nudging the highlight's own triangles
/// gives it a real, if small, depth advantage that doesn't depend on the
/// blend pass's depth test being trustworthy at all.
///
/// Bug fix (on-device feedback: selecting a non-visible face - e.g. the far
/// side of a cube, reached via "Select Other" - highlighted the *wrong*
/// side, appearing to sit inside the solid): this used to nudge every
/// triangle towards [vm.Vector3] `cameraPosition` (the same direction
/// [biasSegmentsTowardCamera] still uses for edges, where it's harmless -
/// an edge polyline has no "outward side" to get backwards). For an
/// ordinary front-facing selection, "towards camera" and "the face's own
/// outward normal" roughly agree, so this looked fine - but for a
/// far/hidden face, the true outward normal points *away* from the camera
/// while "towards camera" points *through* the solid's interior, pushing
/// the highlight the wrong way. Nudging along each triangle's own outward
/// normal instead - computed the identical way [triangleHighlightBuffers]
/// below already derives its own front-face normal, from the triangle's
/// real vertex winding (`(b - a).cross(c - a)`), so the two always
/// agree - fixes the far-face case and is a no-op change for the ordinary
/// front-facing one (near-camera and outward-normal directions still
/// roughly coincide there).
List<(vm.Vector3, vm.Vector3, vm.Vector3)> biasTrianglesAlongNormal(
  List<(vm.Vector3, vm.Vector3, vm.Vector3)> triangles,
  double amount,
) {
  (vm.Vector3, vm.Vector3, vm.Vector3) biased(vm.Vector3 a, vm.Vector3 b, vm.Vector3 c) {
    final cross = (b - a).cross(c - a);
    if (cross.length2 < 1e-12) return (a.clone(), b.clone(), c.clone());
    final offset = cross.normalized() * amount;
    return (a + offset, b + offset, c + offset);
  }

  return [for (final triangle in triangles) biased(triangle.$1, triangle.$2, triangle.$3)];
}

/// Builds the [Node] rendering [segments] as [color]d polylines - one
/// [MeshPrimitive] per segment, combined into a single [Mesh]/[Node] so
/// they share one per-frame `updateForCamera` scan (see `PartViewport`'s
/// `_ScenePainter`), the same pattern [buildSketchGeometryNode] uses.
///
/// Uses [AlphaMode.opaque] - reverted back from a brief [AlphaMode.blend]
/// experiment (see git history) that turned out to make things worse, not
/// better: on-device testing after that switch showed edges rendering
/// through solid bodies *completely* (not the glancing-angle flicker this
/// file's other fixes target) - the same "renders through the body
/// regardless of what's in front of it" signature independently confirmed
/// for [buildHighlightFacesNode]'s face highlights, which have used
/// `AlphaMode.blend` (the translucent pass) unchanged since Stage 23. The
/// working theory, backed by both of these independently reproducing the
/// same failure mode the moment something moved onto the translucent pass:
/// `flutter_scene` 0.18.1's translucent pass is *supposed to* (per its own
/// source - see `buildHighlightFacesNode`'s doc comment) depth-test against
/// the same buffer the opaque pass writes, but does not reliably do so on
/// at least the on-device hardware this was tested against. The opaque
/// pass, in contrast, has only ever shown the smaller, separate
/// glancing-angle flicker these edges already have other fixes for -
/// never a wholesale occlusion failure - so it's the one worth trusting
/// for anything that actually needs to be hidden behind other geometry.
///
/// `AlphaMode.opaque` "ignores alpha" per [UnlitMaterial]'s own doc
/// comment, so a partial-alpha edge color (e.g. a selected-edge highlight)
/// renders fully solid rather than translucent - an accepted, temporary
/// trade-off for correct occlusion, same as [buildHighlightFacesNode]'s.
///
/// GPU-bound (`PolylineGeometry`'s underlying updatable `MeshGeometry`), so
/// - like [geometryFromMesh] - this cannot be exercised in a headless
/// `flutter test` run; [edgeSegmentsFromMesh]/[biasSegmentsTowardCamera]
/// above are the pure, testable counterparts for this data's actual content.
Node buildMeshEdgesNode(
  List<(vm.Vector3, vm.Vector3)> segments, {
  required vm.Vector4 color,
  double width = kEdgeStrokeWidth,
  PolylineCap cap = PolylineCap.butt,
  bool alwaysOnTop = false,
  bool translucent = false,
}) {
  // On-device feedback ("points are not visible"): a round cap's own
  // triangle-fan disk (see [vertexMarkerSegments]'s doc comment) reads as
  // back-facing under this renderer's default counter-clockwise-front
  // convention (Material.bind's own doc comment) and gets silently culled
  // regardless of width - see [buildSketchGeometryNode]'s own doc comment
  // for the full story. `doubleSided` is only honored for opaque
  // materials (also that doc comment), which this already is.
  //
  // [alwaysOnTop] opts into [AlwaysOnTopMaterial] instead - used for the
  // actively-edited Sketch's own hover/selection highlights, which must
  // stay visible over a Body the same way its committed geometry already
  // does (see that class's own doc comment). Left false by default so Body
  // highlights keep the normal depth-tested behavior documented above (a
  // highlighted Body edge behind another Body face should stay hidden).
  final material = alwaysOnTop
      ? (AlwaysOnTopMaterial()
        ..alphaMode = AlphaMode.opaque
        ..baseColorFactor = color
        ..doubleSided = true)
      : (NormalDepthUnlitMaterial()
        ..alphaMode = translucent ? AlphaMode.blend : AlphaMode.opaque
        ..baseColorFactor = color
        ..doubleSided = true);

  final primitives = <MeshPrimitive>[
    for (final segment in segments)
      MeshPrimitive(
        PolylineGeometry([segment.$1, segment.$2], width: width, cap: cap),
        material,
      ),
  ];

  return Node(name: 'mesh-edges', mesh: Mesh.primitives(primitives: primitives));
}

/// A1: one [LineSegmentsGeometry] for a whole body's edges - [positions] is six floats per segment (the backend's
/// `mesh.edges` layout, see `edgePositions`). Static GPU data: drawn as one instanced call, expanded into camera-facing
/// quads in the vertex shader, so it costs no per-frame CPU work and is never rebuilt when the camera moves. [width]
/// is in world units; the viewport sets it every frame from the camera (`worldUnitsPerPixel`).
///
/// GPU-bound, so - like [buildMeshEdgesNode] - not covered by `flutter test`; the logic around it is in
/// `edge_batching.dart`.
LineSegmentsGeometry buildBatchedEdgesGeometry(Float32List positions, {double width = 0.01}) =>
    LineSegmentsGeometry(LineSegmentData(positions: positions), width: width);

/// A1: a [Node] drawing [geometry] (which several nodes may share, A2) in [color], opaque and double-sided with the
/// same depth-tested material [buildMeshEdgesNode] uses. The node's `localTransform` places it.
Node buildBatchedEdgesNode(LineSegmentsGeometry geometry, {required vm.Vector4 color}) {
  final material = NormalDepthUnlitMaterial()
    ..alphaMode = AlphaMode.opaque
    ..baseColorFactor = color
    ..doubleSided = true;
  return Node(name: 'mesh-edges-batched', mesh: Mesh(geometry, material));
}

/// Stage 23 Item 3: thicker than [kEdgeStrokeWidth] for both hover and
/// selected edge highlights - "colour change + thickness increase" per the
/// brief - the two states are told apart by colour alone, not by a further
/// width difference between them.
const double kHighlightEdgeStrokeWidth = kEdgeStrokeWidth * 3;

/// Stage 23 Item 3: width (screen pixels, same [PolylineGeometry] convention
/// as [kEdgeStrokeWidth]) of the "small filled circle" vertex highlight
/// marker [buildVertexMarkersNode] renders.
const double kVertexMarkerWidth = 8.0;

/// Turns each of [positions] into a near-zero-length segment - the pure,
/// testable step behind [buildVertexMarkersNode]'s "fake dot" trick: a
/// [PolylineGeometry] segment too short to see as a line, given a large
/// [kVertexMarkerWidth], renders as a constant on-screen-size dot regardless
/// of camera distance (since that width is in screen pixels, not world
/// units - see [kEdgeStrokeWidth]'s doc comment), with no dedicated
/// point-sprite primitive needed.
List<(vm.Vector3, vm.Vector3)> vertexMarkerSegments(List<vm.Vector3> positions) => [
      for (final p in positions) (p, p + vm.Vector3(1e-5, 1e-5, 1e-5)),
    ];

/// Builds a [Node] rendering [positions] as small constant-screen-size dot
/// markers - Stage 23 Item 3's vertex highlight. GPU-bound (delegates to
/// [buildMeshEdgesNode]), so cannot be exercised in a headless `flutter
/// test` run; [vertexMarkerSegments] above is the pure, testable
/// counterpart for this data's actual content.
///
/// Passes [PolylineCap.round] explicitly - [PolylineGeometry]'s own default
/// is [PolylineCap.butt], which on a near-zero-length segment (as
/// [vertexMarkerSegments] builds) draws a flat-capped sliver with virtually
/// no extent along the line's direction rather than a filled circle, since
/// nothing then extends the geometry past each endpoint. Round caps add a
/// camera-facing disk at each endpoint, which is what actually makes this
/// "fake dot" trick render as a dot instead of being invisible.
Node buildVertexMarkersNode(
  List<vm.Vector3> positions, {
  required vm.Vector4 color,
  double width = kVertexMarkerWidth,
  bool alwaysOnTop = false,
  bool translucent = false,
}) =>
    buildMeshEdgesNode(
      vertexMarkerSegments(positions),
      color: color,
      width: width,
      cap: PolylineCap.round,
      alwaysOnTop: alwaysOnTop,
      translucent: translucent,
    );

/// Pure vertex/index buffer builder for an ad-hoc triangle list (not a full
/// [MeshDto]) - the testable counterpart to [buildHighlightFacesNode], the
/// same split [meshBuffersFromMesh]/[geometryFromMesh] use above. Each
/// triangle's face normal is computed via cross product, since these ad-hoc
/// highlight triangles (unlike a [MeshDto]'s real ones) carry no separate
/// per-vertex normal data of their own; a degenerate (zero-area) triangle's
/// normal is left as the zero vector rather than dividing by zero.
///
/// Each input triangle is emitted twice — once with original winding (front
/// face) and once with reversed winding (back face) — so highlights are
/// visible from either side of a surface, working around flutter_scene/
/// Impeller's back-face culling.
MeshBuffers triangleHighlightBuffers(List<(vm.Vector3, vm.Vector3, vm.Vector3)> triangles) {
  // Two passes per input triangle: front-face then back-face.
  final totalTriCount = triangles.length * 2;
  final vertexCount = totalTriCount * 3;
  final vertexData = Float32List(vertexCount * kVertexFloats);

  // The normal is computed from the corners in the order given (a, b, c);
  // the corners are then written with the 2nd and 3rd swapped, for
  // flutter_scene 0.23's flipped front-face winding (docs/flutter-scene-0.24-and-stable-plan.md,
  // Phase 2 step 6). The normal values stay what they were before.
  void writeTriangle(int triIdx, vm.Vector3 a, vm.Vector3 b, vm.Vector3 c) {
    final corners = [a, c, b];
    final cross = (b - a).cross(c - a);
    final normal = cross.length2 < 1e-12 ? vm.Vector3.zero() : cross.normalized();
    for (var i = 0; i < 3; i++) {
      final position = corners[i];
      writeUnskinnedVertex(
        vertexData,
        triIdx * 3 + i,
        px: position.x,
        py: position.y,
        pz: position.z,
        nx: normal.x,
        ny: normal.y,
        nz: normal.z,
      );
    }
  }

  for (var t = 0; t < triangles.length; t++) {
    final (a, b, c) = triangles[t];
    writeTriangle(t, a, b, c);                      // front face
    writeTriangle(t + triangles.length, a, c, b);   // back face (reversed winding)
  }

  // Uint32 for the same reason [meshBuffersFromMesh]'s own indices are (see
  // [MeshBuffers]'s doc comment) - a highlight covering enough triangles
  // (e.g. every face of a dense Body selected at once, doubled here for
  // front+back) can exceed a 16-bit index's range too.
  final indices = Uint32List(vertexCount);
  for (var i = 0; i < vertexCount; i++) {
    indices[i] = i;
  }
  return MeshBuffers(
    vertexData: vertexData,
    vertexCount: vertexCount,
    indexData: ByteData.sublistView(indices),
  );
}

/// Builds a [Node] rendering [triangles] as a flat tint - Stage 23 Item 3's
/// face highlight. GPU-bound (`UnskinnedGeometry.uploadVertexData`, same as
/// [geometryFromMesh]), so cannot be exercised in a headless `flutter test`
/// run; [triangleHighlightBuffers] above is the pure, testable counterpart
/// for this data's actual content.
///
/// Forced to [AlphaMode.opaque] instead of the originally-intended
/// [AlphaMode.blend] "subtle translucent tint" look, in response to a real
/// on-device report that a highlighted face on the far side of a body
/// renders through it (i.e. isn't occluded), reproduced with *no* edges
/// involved at all. This should not have been necessary per
/// `flutter_scene` 0.18.1's own source (its translucent pass is documented
/// to depth-test against the same buffer the opaque pass writes), but
/// switching this from `AlphaMode.blend` to `AlphaMode.opaque` is
/// corroborated by an independent, matching on-device regression: routing
/// [buildMeshEdgesNode]'s edges through the same translucent pass (an
/// intermediate fix, since reverted - see its own doc comment) made edges
/// go from "mostly correct, occasional glancing-angle flicker" to
/// "renders through the body with total disregard for what's in front of
/// it" - the same failure signature this face-highlight bug has. Working
/// theory: the translucent pass's depth test is not reliably functioning
/// on at least the on-device hardware this was tested against, so nothing
/// that needs real occlusion should use it, regardless of what the engine's
/// own source says it ought to do.
///
/// `AlphaMode.opaque` "ignores alpha" (per [UnlitMaterial]'s own doc
/// comment), so [color]'s partial alpha no longer has any visual effect -
/// the highlight renders as a fully solid/saturated tint rather than a
/// translucent one, an accepted trade-off for correct occlusion.
///
/// [alwaysOnTop] opts into [AlwaysOnTopMaterial] instead of the normal
/// depth-tested [UnlitMaterial] above - same trade-off [buildMeshEdgesNode]
/// already makes for its own [alwaysOnTop] case, applied here too for the
/// "Select other" candidate-highlight case (on-device feedback: a
/// candidate the user explicitly picked from that list should always be
/// visible, not hidden behind whichever face happens to be nearer the
/// camera). Left false by default so ordinary hover highlights keep the
/// ordinary occlusion-correct behavior documented above.
Node buildHighlightFacesNode(
  List<(vm.Vector3, vm.Vector3, vm.Vector3)> triangles, {
  required vm.Vector4 color,
  bool alwaysOnTop = false,
}) {
  final geometry = highlightFacesGeometry(triangles);
  final material = alwaysOnTop
      ? (AlwaysOnTopMaterial()
        ..alphaMode = AlphaMode.opaque
        ..baseColorFactor = color)
      : (NormalDepthUnlitMaterial()
        ..alphaMode = AlphaMode.opaque
        ..baseColorFactor = color);
  return Node(name: 'highlight-faces', mesh: Mesh(geometry, material));
}

/// The GPU geometry of [buildHighlightFacesNode] / [buildGhostFacesNode]: [triangles], each drawn from both sides. GPU-bound.
UnskinnedGeometry highlightFacesGeometry(List<(vm.Vector3, vm.Vector3, vm.Vector3)> triangles) {
  final buffers = triangleHighlightBuffers(triangles);
  final geometry = UnskinnedGeometry();
  geometry.uploadVertexData(
    ByteData.sublistView(buffers.vertexData),
    buffers.vertexCount,
    buffers.indexData,
    indexType: gpu.IndexType.int32,
  );
  return geometry;
}

/// The see-through faces of a selected thing that is hidden (`hidden_selection.dart`): [geometry] (from [highlightFacesGeometry], which
/// several nodes may share) placed by [transform], blended with [color]'s own alpha. Unlike [buildHighlightFacesNode] there is no solid
/// surface underneath it, so the translucent pass its doc comment avoids is what is wanted here. GPU-bound.
Node buildGhostFacesNode(UnskinnedGeometry geometry, {required vm.Vector4 color, required vm.Matrix4 transform}) {
  final material = NormalDepthUnlitMaterial()
    ..alphaMode = AlphaMode.blend
    ..baseColorFactor = color;
  return Node(name: 'hidden-selection-faces', localTransform: transform, mesh: Mesh(geometry, material));
}

/// On-device feedback ("the selected face colour was very similar to the
/// body colour I had selected"): [PartViewport]'s selected-face highlight
/// used to be one fixed color, which is guaranteed to eventually collide
/// with *some* user-chosen Body Colour. Picks whichever entry in
/// [palette] is furthest (by squared RGB distance - cheap, and monotonic
/// with true distance so it picks the same winner) from [referenceColor],
/// so the highlight stays visually distinct regardless of what the body
/// itself is colored. [palette] must be non-empty.
vm.Vector4 highContrastColorFrom(List<vm.Vector4> palette, vm.Vector4 referenceColor) {
  double distanceSquared(vm.Vector4 a, vm.Vector4 b) {
    final dr = a.x - b.x, dg = a.y - b.y, db = a.z - b.z;
    return dr * dr + dg * dg + db * db;
  }

  return palette.reduce(
    (best, candidate) =>
        distanceSquared(candidate, referenceColor) > distanceSquared(best, referenceColor) ? candidate : best,
  );
}

/// Assembly support Phase 4 (`docs/assembly-scope.md` §3): the client-side
/// counterpart to `backend/app/document/assembly.py`'s own `RigidTransform`
/// composition math - converts the wire form (translation + axis-angle
/// rotation, applied rotate-then-translate, per that backend dataclass's
/// own docstring) into the `Matrix4` `flutter_scene`'s `Node.localTransform`
/// expects, so [PartViewport] can place a placed Occurrence instance's
/// (dedup'd, Phase 2) geometry at its own world position without baking the
/// transform into the vertex data itself.
///
/// [Matrix4.compose] applies scale, then rotation, then translation to a
/// point - exactly "rotate then translate" with `scale` fixed at
/// `(1, 1, 1)`, since `RigidTransform` has no scale field at all (an
/// Occurrence never scales its target Part - decision #2's data model). A
/// near-zero-length [RigidTransformDto.rotationAxis] (the identity-rotation
/// case every fresh Occurrence starts at, before a user ever mates/moves
/// it) is treated as no rotation rather than normalizing a degenerate
/// vector, mirroring `assembly.py`'s own backend-side handling of the same
/// case.
vm.Matrix4 matrix4FromRigidTransform(RigidTransformDto transform) {
  final translation = vm.Vector3(
    transform.translation[0],
    transform.translation[1],
    transform.translation[2],
  );
  final axis = vm.Vector3(
    transform.rotationAxis[0],
    transform.rotationAxis[1],
    transform.rotationAxis[2],
  );
  final rotation = axis.length2 < 1e-12
      ? vm.Quaternion.identity()
      : vm.Quaternion.axisAngle(axis.normalized(), transform.rotationAngleDegrees * math.pi / 180);
  return vm.Matrix4.compose(translation, rotation, vm.Vector3(1, 1, 1));
}

/// Assembly support Phase 12 (`docs/assembly-scope.md` §6 `[18]`): the
/// client-side counterpart to `backend/app/document/assembly.py`'s own
/// `compose(parent, child)` - the world-space [RigidTransformDto] of a
/// nested Occurrence placed by [child] (relative to its own immediate
/// parent) inside a parent instance whose own world placement is [parent] -
/// what [PartScreen._displayAssemblyInstances]'s live-drag overlay needs
/// once the gizmo can target a direct child of a focused sub-assembly, not
/// just a top-level Occurrence (whose local and world transforms happened
/// to coincide, so no composition was ever needed before this phase).
///
/// Built via [matrix4FromRigidTransform] + [vm.Matrix4.decompose] rather
/// than hand-rolled quaternion algebra - `parentMatrix * childMatrix`
/// already has exactly the "apply child first, then parent" semantics
/// `assembly.py`'s own `compose` docstring describes (the standard
/// matrix-composition convention, and the same one every Node in this
/// screen's own `flutter_scene` graph already relies on for parent-child
/// placement), and `decompose` is vector_math's own well-tested inverse of
/// [matrix4FromRigidTransform]'s `Matrix4.compose` - composing two
/// `RigidTransformDto`s by hand here would mean re-deriving that inverse's
/// own edge cases (near-identity rotation, axis sign) instead of reusing
/// them. Scale is always `(1, 1, 1)` on both sides (`matrix4FromRigidTransform`'s
/// own doc comment - `RigidTransform` has no scale field), so the composed
/// scale is always `(1, 1, 1)` too and is discarded.
RigidTransformDto composeRigidTransforms(RigidTransformDto parent, RigidTransformDto child) {
  return _rigidTransformFromMatrix4(matrix4FromRigidTransform(parent) * matrix4FromRigidTransform(child));
}

/// [composeRigidTransforms]'s exact inverse: given [parent]'s own world
/// placement and [world] (a *world*-space transform of something placed
/// inside it), returns the *local* transform (relative to [parent]) that
/// [composeRigidTransforms] would need to reproduce [world].
///
/// Assembly support Phase 12: what `PartScreen._onComponentGizmoDragEnd`
/// needs once the gizmo's own on-screen basis is fed a nested target's
/// composed *world* transform (so it renders/hit-tests/drags at the correct
/// on-screen position - `PartViewport.selectedOccurrenceTransform`'s own
/// doc comment: this widget "derives the gizmo's actual world-space
/// placement" straight from whatever it's given, with no parent-transform
/// conversion of its own) - the live-drag result it produces is therefore
/// also world-space, but the backend's `Occurrence.transform` (what
/// `updateOccurrenceTransform` persists) is always local to the
/// Occurrence's own immediate parent, so that result must be converted back
/// before it's ever PATCHed. `inverse(parentMatrix) * worldMatrix` is the
/// standard "undo the parent's own contribution" decomposition - the exact
/// inverse of `composeRigidTransforms`'s own `parentMatrix * childMatrix`.
RigidTransformDto localRigidTransformRelativeTo(RigidTransformDto parent, RigidTransformDto world) {
  final inverseParent = matrix4FromRigidTransform(parent).clone()..invert();
  return _rigidTransformFromMatrix4(inverseParent * matrix4FromRigidTransform(world));
}

/// Assembly support Phase 20 Stage 2 (`docs/assembly-scope.md` §6 `[24]`):
/// [worldRay] re-expressed in the local frame [worldTransform] places its
/// own content at - `PartViewportState._toLocalRay`'s own pure math,
/// extracted here (mirroring [composeRigidTransforms]/
/// [localRigidTransformRelativeTo]'s own precedent of keeping transform
/// math testable in this file rather than buried in the widget) so it has
/// direct unit-test coverage independent of any GPU/widget context.
///
/// [worldRay.origin] is a point - transformed by the *full* inverse
/// (rotation and translation). [worldRay.direction] is a direction -
/// transformed by the inverse's rotation component only
/// ([vm.Matrix4.rotated3]); translating a direction vector is meaningless.
///
/// Correctness property this function relies on, and that its own tests
/// verify directly: [worldTransform] (built by [matrix4FromRigidTransform]
/// from a `RigidTransform`, `docs/assembly-scope.md` §1) is always a pure
/// rotation+translation, never a scale - its inverse is therefore also a
/// rigid isometry, so `localRayFromWorldRay(t, worldRay).at(s)` and
/// `worldRay.at(s)` name the same physical point (in their own respective
/// frames) for any shared parameter `s`. This is what lets a hit-test
/// `rayT` computed against the *local* ray this returns stay directly
/// comparable to one computed against the original *world* ray - no
/// renormalization needed between a local-space candidate (a Body face)
/// and a world-space one (a fixed reference plane) competing in the same
/// `reduce`-by-`rayT` loop.
vm.Ray localRayFromWorldRay(vm.Matrix4 worldTransform, vm.Ray worldRay) {
  final inverse = worldTransform.clone()..invert();
  return vm.Ray.originDirection(inverse.transformed3(worldRay.origin), inverse.rotated3(worldRay.direction));
}

RigidTransformDto _rigidTransformFromMatrix4(vm.Matrix4 matrix) {
  final translation = vm.Vector3.zero();
  final rotation = vm.Quaternion.identity();
  final scale = vm.Vector3.zero();
  matrix.decompose(translation, rotation, scale);
  final axis = rotation.axis;
  return RigidTransformDto(
    translation: [translation.x, translation.y, translation.z],
    rotationAxis: [axis.x, axis.y, axis.z],
    rotationAngleDegrees: rotation.radians * 180 / math.pi,
  );
}

/// Assembly support Phase 4: the opacity half of "opacity/selectability
/// split for non-primary Parts in the focus stack" (`docs/assembly-
/// scope.md` §3) - pure and directly unit-testable, kept separate from
/// [buildAssemblyInstanceNode]'s own GPU-bound Node construction the same
/// way [matrix4FromRigidTransform] keeps its own math separate from that
/// Node's placement.
///
/// While no focus has been pushed yet (`AssemblyFocusStack.isFocused ==
/// false` - ordinary top-level assembly browsing), every instance renders
/// fully opaque; the caller passes `focusActive: false` in exactly that
/// case, before ever checking which instance is "the" focused one, so
/// [isFocusedInstance] is meaningless (and ignored) there. Once a focus
/// *is* active, only the one instance whose own target Part is
/// `AssemblyFocusStack.current` stays opaque - every other instance (and,
/// separately, the root Part's own local content - see `PartViewport.
/// _syncMeshNode`'s own use of [kNonPrimaryAssemblyOpacity]) fades to
/// [kNonPrimaryAssemblyOpacity], the "this is context, not what you're
/// working on right now" signal.
double assemblyInstanceOpacity({required bool focusActive, required bool isFocusedInstance}) =>
    (!focusActive || isFocusedInstance) ? 1.0 : kNonPrimaryAssemblyOpacity;

/// Fixed translucency for a peer/parent instance once a focus is active -
/// see [assemblyInstanceOpacity]'s own doc comment. Not user-adjustable
/// (unlike [PartViewport.bodyOpacity]'s own Transparency slider) - this is
/// a fixed "you are not editing this right now" signal, not a rendering
/// preference.
const double kNonPrimaryAssemblyOpacity = 0.25;

/// "Select Other" preview: mid-level dim for every body/instance that is NOT
/// the long-pressed candidate's own owner while `PartViewport.highlightOverride`
/// is set - distinct from [kNonPrimaryAssemblyOpacity]'s focus-fade signal
/// (an unrelated "you are not editing this right now" meaning) so the two
/// compose independently (`PartViewportState._isHighlightOwner`'s callers
/// take `math.min` of the two rather than picking one).
const double kSelectOtherDimOpacity = 0.5;

/// Assembly support Phase 4: builds the [Node] rendering one placed
/// Occurrence instance's own Body mesh - [_syncMeshNode]'s sibling for
/// assembly-instance rendering (`PartViewport._syncAssemblyInstanceNodes`),
/// needed because a placed instance's opacity/placement are genuinely
/// *per-instance* concerns [_syncMeshNode]'s own single `widget.bodyOpacity`/
/// implicit-identity-transform Node has no way to express - see `docs/
/// assembly-scope.md` §3's Phase 4 "opacity/selectability split for
/// non-primary Parts" and [assemblyInstanceOpacity]/
/// [matrix4FromRigidTransform] for the two pure computations that feed it.
///
/// [opacity] below `1.0` switches to [AlphaMode.blend] plus double-sided
/// winding (via [geometryFromMesh]'s own `doubleSidedWinding`) - the same
/// face-culling fix [meshBuffersFromMesh]'s own doc comment already
/// established for [PartViewport]'s ordinary Body Transparency slider,
/// needed again here since this is a second, independent translucency
/// source. [tint] defaults to a fixed neutral colour, not
/// [PartViewport.bodyColourHex] - every placed instance with no [tint]
/// given renders with that same neutral material regardless of which Part
/// it places.
///
/// Bug report (assembly testing): [tint] itself used to be reachable only
/// from [kMatePreviewTint] (this doc comment's own former "no per-Part
/// colour exists in the data model yet" gap) - `PartViewport.
/// _syncAssemblyInstanceNodes` now also feeds it a real per-Occurrence
/// override (`AssemblyOccurrenceInstanceDto.color`, backed by
/// `Occurrence.color` - the Assembly tree's own colour-disc row), the same
/// param, no new plumbing needed here.
///
/// GPU-bound (delegates to [geometryFromMesh]), so - like every other
/// Node-builder in this file - this cannot be exercised in a headless
/// `flutter test` run; [matrix4FromRigidTransform]/[assemblyInstanceOpacity]
/// above are this function's pure, directly-testable counterparts. Callers
/// are expected to skip an empty [mesh] themselves, the same convention
/// [_syncMeshNode]'s own per-Body loop already uses for [geometryFromMesh].
Node buildAssemblyInstanceNode(
  MeshDto mesh, {
  required vm.Matrix4 localTransform,
  required double opacity,
  // Test report item 3 (New Mate ghost preview): lets
  // `PartViewport._syncMatePreviewNode` reuse this same builder with a
  // distinctive tint instead of the neutral default every ordinary placed
  // instance already renders with - a preview needs to read as "not real
  // geometry yet", not just "translucent" (which
  // `assemblyInstanceOpacity`'s own non-primary-focus fade already means).
  // Bug report (assembly testing): also what `_syncAssemblyInstanceNodes`
  // feeds a real per-Occurrence colour override through - see this
  // function's own doc comment above.
  // RGB only; alpha always comes from [opacity] below, matching every
  // pre-existing call site's exact prior color when this is omitted.
  vm.Vector3? tint,
  // The viewport passes its scene roughness / fixed metallic so a placed instance matches the root's own bodies; the
  // defaults are the old fixed values (mate / pattern ghosts keep them).
  double roughness = 0.6,
  double metallic = 0.1,
}) {
  final isTranslucent = opacity < 1.0;
  final geometry = geometryFromMesh(mesh, doubleSidedWinding: isTranslucent);
  // An unpainted instance looks like an unpainted root body: the same default grey (was a hard-coded 0.68, 0.72, 0.78).
  final color = tint ?? vector4FromHex(ViewPreferences.defaultBodyColourHex).xyz;
  final material = NormalDepthPhysicallyBasedMaterial()
    ..alphaMode = isTranslucent ? AlphaMode.blend : AlphaMode.opaque
    ..baseColorFactor = vm.Vector4(color.x, color.y, color.z, opacity)
    ..roughnessFactor = roughness
    ..metallicFactor = metallic;
  return Node(name: 'assembly-instance', localTransform: localTransform, mesh: Mesh(geometry, material));
}

/// Test report item 3: the ghost preview's own fixed opacity/tint - a
/// desaturated blue, distinct from [kNonPrimaryAssemblyOpacity]'s neutral
/// dimming (that means "context, not what you're editing"; this means "not
/// placed yet, only a proposal"). Not user-adjustable, the same "fixed
/// signal, not a rendering preference" precedent [kNonPrimaryAssemblyOpacity]
/// itself already sets.
const double kMatePreviewOpacity = 0.45;
final vm.Vector3 kMatePreviewTint = vm.Vector3(0.30, 0.58, 0.95);

// (The ghost preview's own step maths - `linearPatternPreviewStep` / `circularPatternPreviewStep` - was replaced by `patternCopyPose`
// in `assembly/pattern_copy_pose.dart`, which mirrors the backend exactly, `orient_with_rotation` and skipped copies included.)

/// One ghost instance [PartViewport]'s own [PartViewport.
/// componentPatternPreviewInstances] renders while [ComponentPatternPanel]
/// is open - [partId] selects which Part's geometry to draw (the pattern's
/// source Occurrence's own target Part), [worldTransform] is that geometry's
/// already-fully-composed forecast placement (the source Occurrence's own
/// current world transform with the pattern's step applied, `patternCopyPose`).
class ComponentPatternPreviewInstance {
  final String partId;
  final vm.Matrix4 worldTransform;

  const ComponentPatternPreviewInstance({required this.partId, required this.worldTransform});
}
