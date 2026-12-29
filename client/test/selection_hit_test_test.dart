import 'dart:ui' show Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/viewport3d/reference_planes.dart' show ReferencePlaneKind;
import 'package:didsa_cad_client/viewport3d/selection_filter.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:didsa_cad_client/viewport3d/sketch_geometry_3d.dart';

void main() {
  // Every ray below travels straight down +Z from the origin - the
  // worked-out pixel-distance numbers in each test's comments assume this
  // exact ray plus a 800x600 viewport at the default 45-degree vertical
  // FOV (kCameraVerticalFovRadians): at depth z, one screen pixel covers
  // `2 * z * tan(22.5deg) / 600` world units.
  final straightDownZ = vm.Ray.originDirection(vm.Vector3(0, 0, 0), vm.Vector3(0, 0, 1));
  const viewportSize = Size(800, 600);

  group('hitTestVertices', () {
    test('a vertex within the pixel radius at its depth is hit', () {
      // At depth 10, world-units-per-pixel ~= 0.0138, so 9px ~= 0.1243
      // world units - this vertex sits 0.05 off the ray, well inside.
      final hit = hitTestVertices(
        straightDownZ,
        viewportSize,
        [vm.Vector3(0.05, 0, 10)],
        [3],
      );
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 3));
    });

    test('a vertex outside the pixel radius at its depth is not hit', () {
      // 0.2 world units off the ray at depth 10 is ~14.5px - past the
      // default 9px radius.
      final hit = hitTestVertices(
        straightDownZ,
        viewportSize,
        [vm.Vector3(0.2, 0, 10)],
        [3],
      );
      expect(hit, isNull);
    });

    test('a vertex behind the ray origin is never hit', () {
      final hit = hitTestVertices(
        straightDownZ,
        viewportSize,
        [vm.Vector3(0, 0, -5)],
        [3],
      );
      expect(hit, isNull);
    });

    test('the nearer of two in-radius vertices wins', () {
      final hit = hitTestVertices(
        straightDownZ,
        viewportSize,
        [vm.Vector3(0.05, 0, 10), vm.Vector3(0.01, 0, 10)],
        [3, 9],
      );
      expect(hit?.entity.id, 9);
    });
  });

  group('hitTestEdges', () {
    test('a segment whose closest point to the ray is within radius is hit', () {
      final hit = hitTestEdges(
        straightDownZ,
        viewportSize,
        [(vm.Vector3(0.05, -1, 10), vm.Vector3(0.05, 1, 10))],
        [5],
      );
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.edge, id: 5));
    });

    test('a segment whose closest point is outside radius is not hit', () {
      final hit = hitTestEdges(
        straightDownZ,
        viewportSize,
        [(vm.Vector3(0.5, -1, 10), vm.Vector3(0.5, 1, 10))],
        [5],
      );
      expect(hit, isNull);
    });

    test('the segment endpoint is respected: the closest point cannot fall outside it', () {
      // The infinite line through this segment passes within 0.05 of the
      // ray at y=0, but the segment itself only spans y in [1, 2] - its
      // nearest actual point is the y=1 endpoint, far from the ray.
      final hit = hitTestEdges(
        straightDownZ,
        viewportSize,
        [(vm.Vector3(0.05, 1, 10), vm.Vector3(0.05, 2, 10))],
        [5],
      );
      expect(hit, isNull);
    });

    test('a segment entirely behind the ray origin is never hit', () {
      final hit = hitTestEdges(
        straightDownZ,
        viewportSize,
        [(vm.Vector3(0, -1, -5), vm.Vector3(0, 1, -5))],
        [5],
      );
      expect(hit, isNull);
    });
  });

  group(
      'on-device feedback ("when in orthographic view looking directly at the canvas, picking '
      'an arc picks its chord instead; picking a circle errors - rotating the camera away fixes '
      'it"): orthographicHalfHeight', () {
    // Two segments straddling the ray's own axis (closest point at y=0, same
    // shape as hitTestEdges' own tests above) at different depths: A is
    // genuinely closer to the ray in real world-space terms (0.05 off-axis)
    // than B (0.3 off-axis, 6x farther) - the nearer one should always win.
    // Without a projection-aware pixel-distance conversion, depth alone can
    // flip that: the perspective-camera-shaped default formula scales
    // world-units-per-pixel *up* with depth, so B's much larger real
    // world-space offset still converts to a *smaller* pixel distance
    // purely because it's farther away, letting it incorrectly outrank A -
    // exactly the "picked the chord (whose own polyline segments, sharing
    // both endpoints with the real arc, sit at a different depth along a
    // straight-on ray) instead of the arc" symptom reported. Passing the
    // orthographic camera's own real halfHeight fixes the ranking by making
    // world-units-per-pixel constant regardless of depth, same as real
    // orthographic projection actually behaves.
    final segmentA = (vm.Vector3(0.05, -1, 10), vm.Vector3(0.05, 1, 10));
    final segmentB = (vm.Vector3(0.3, -1, 100), vm.Vector3(0.3, 1, 100));

    test('without it, the farther-but-more-off-axis segment can incorrectly outrank the nearer one', () {
      final hit = hitTestEdges(straightDownZ, viewportSize, [segmentA, segmentB], [1, 2]);
      expect(hit?.entity.id, 2, reason: 'B (farther off-axis) wins purely from depth-scaling, without the fix');
    });

    test('with it, the genuinely nearer (in world space) segment wins regardless of depth', () {
      final hit = hitTestEdges(
        straightDownZ,
        viewportSize,
        [segmentA, segmentB],
        [1, 2],
        orthographicHalfHeight: 30.0,
      );
      expect(hit?.entity.id, 1, reason: 'A (nearer in real world-space terms) correctly wins once fixed');
    });
  });

  group(
      'on-device feedback ("in orthographic view looking directly at the canvas, picking an arc '
      'picks the chord instead; picking a circle errors - rotating the camera away fixes it"): '
      'pixel-distance ties broken by depth, not array order', () {
    // A straight prism repeats its profile's curve on both its near and far
    // face (e.g. a filleted corner's top and bottom rim) - live-reproduced
    // against a real filleted Body's mesh data: under a straight-down
    // orthographic ray, a point on the near rim and the matching point on
    // the identical far rim sit at the *same* screen position, genuinely
    // zero world-space ray-to-segment distance for both (not merely close -
    // [orthographicHalfHeight]'s own fix above cannot separate them, since
    // there is no nonzero distance for depth-scaling to act on). Both
    // segments below cross the ray's own axis exactly (at y=0), one at
    // depth 10 (the near/top rim), one at depth 20 (the far/bottom rim).
    final nearSegment = (vm.Vector3(-1, 0, 10), vm.Vector3(1, 0, 10));
    final farSegment = (vm.Vector3(-1, 0, 20), vm.Vector3(1, 0, 20));

    test('the nearer of two exactly-tied segments wins when it is listed first', () {
      final hit = hitTestEdges(straightDownZ, viewportSize, [nearSegment, farSegment], [1, 2]);
      expect(hit?.entity.id, 1, reason: 'near segment (depth 10) should win over the tied far one');
    });

    test('the nearer of two exactly-tied segments still wins when it is listed second', () {
      // Before this fix, whichever candidate happened to be tested first
      // won an exact tie (`<` never re-fires for an equal value) - purely
      // an artifact of `MeshDto.edgeIds` iteration order, not which one the
      // camera actually sees. Swapping the array order must not change the
      // winner once depth correctly breaks the tie.
      final hit = hitTestEdges(straightDownZ, viewportSize, [farSegment, nearSegment], [2, 1]);
      expect(hit?.entity.id, 1, reason: 'near segment (depth 10) should still win regardless of iteration order');
    });
  });

  group('Prompt C1: hitTestSketchPoints', () {
    test('a Point within the vertex pixel radius at its depth is hit, tagged with the Feature id', () {
      final hit = hitTestSketchPoints(
        straightDownZ,
        viewportSize,
        'feature-1',
        [vm.Vector3(0.05, 0, 10)],
        ['point-a'],
      );
      expect(
        hit?.entity,
        const SelectionEntityRef(
          kind: SelectionEntityKind.sketchPoint,
          sketchFeatureId: 'feature-1',
          sketchEntityId: 'point-a',
        ),
      );
    });

    test('a Point outside the pixel radius at its depth is not hit', () {
      final hit = hitTestSketchPoints(
        straightDownZ,
        viewportSize,
        'feature-1',
        [vm.Vector3(0.2, 0, 10)],
        ['point-a'],
      );
      expect(hit, isNull);
    });

    test('the nearer of two in-radius Points wins', () {
      final hit = hitTestSketchPoints(
        straightDownZ,
        viewportSize,
        'feature-1',
        [vm.Vector3(0.05, 0, 10), vm.Vector3(0.01, 0, 10)],
        ['point-a', 'point-b'],
      );
      expect(hit?.entity.sketchEntityId, 'point-b');
    });
  });

  group('hitTestSketchLineMidpoints', () {
    // A segment from (-1, 0, 10) to (1.1, 0, 10): midpoint (0.05, 0, 10), 0.05 world units off the ray.
    final segments = [(vm.Vector3(-1, 0, 10), vm.Vector3(1.1, 0, 10))];

    test('a Line midpoint within the vertex pixel radius is hit as a mid:<lineId> Sketch Point', () {
      final hit = hitTestSketchLineMidpoints(straightDownZ, viewportSize, 'feature-1', segments, ['line-a']);
      expect(
        hit?.entity,
        const SelectionEntityRef(
          kind: SelectionEntityKind.sketchPoint,
          sketchFeatureId: 'feature-1',
          sketchEntityId: 'mid:line-a',
        ),
      );
    });

    test('the Line itself is not a midpoint hit away from its middle', () {
      final offCentre = [(vm.Vector3(0.5, 0, 10), vm.Vector3(2, 0, 10))];
      expect(hitTestSketchLineMidpoints(straightDownZ, viewportSize, 'feature-1', offCentre, ['line-a']), isNull);
    });

    test('sketchMidpointFor resolves only mid: ids of known Lines', () {
      final midpoint = sketchMidpointFor('mid:line-a', ['line-a'], segments)!;
      expect(midpoint.x, closeTo(0.05, 1e-6));
      expect(midpoint.z, closeTo(10, 1e-6));
      expect(sketchMidpointFor('mid:line-b', ['line-a'], segments), isNull);
      expect(sketchMidpointFor('point-a', ['line-a'], segments), isNull);
    });
  });

  group('Prompt C1: hitTestSketchLines', () {
    test('a segment whose closest point to the ray is within radius is hit, tagged with the Feature id', () {
      final hit = hitTestSketchLines(
        straightDownZ,
        viewportSize,
        'feature-1',
        [(vm.Vector3(0.05, -1, 10), vm.Vector3(0.05, 1, 10))],
        ['line-a'],
      );
      expect(
        hit?.entity,
        const SelectionEntityRef(
          kind: SelectionEntityKind.sketchLine,
          sketchFeatureId: 'feature-1',
          sketchEntityId: 'line-a',
        ),
      );
    });

    test('a segment whose closest point is outside radius is not hit', () {
      final hit = hitTestSketchLines(
        straightDownZ,
        viewportSize,
        'feature-1',
        [(vm.Vector3(0.5, -1, 10), vm.Vector3(0.5, 1, 10))],
        ['line-a'],
      );
      expect(hit, isNull);
    });
  });

  group('On-device feedback fix: hitTestSketchPatternMirrorInstances', () {
    test('a segment within radius is hit, tagged with its owning instance id (not a segment id of its own)', () {
      final hit = hitTestSketchPatternMirrorInstances(
        straightDownZ,
        viewportSize,
        'feature-1',
        [(vm.Vector3(0.05, -1, 10), vm.Vector3(0.05, 1, 10))],
        ['pattern-instance-a'],
      );
      expect(
        hit?.entity,
        const SelectionEntityRef(
          kind: SelectionEntityKind.sketchPatternMirrorInstance,
          sketchFeatureId: 'feature-1',
          sketchEntityId: 'pattern-instance-a',
        ),
      );
    });

    test('a segment outside radius is not hit', () {
      final hit = hitTestSketchPatternMirrorInstances(
        straightDownZ,
        viewportSize,
        'feature-1',
        [(vm.Vector3(0.5, -1, 10), vm.Vector3(0.5, 1, 10))],
        ['pattern-instance-a'],
      );
      expect(hit, isNull);
    });

    test('several segments (e.g. a tessellated Circle) sharing one owning instance id all resolve to that id', () {
      final hit = hitTestSketchPatternMirrorInstances(
        straightDownZ,
        viewportSize,
        'feature-1',
        [
          // Far from the ray - only the second segment is actually close.
          (vm.Vector3(-1, -1, 10), vm.Vector3(-1, 1, 10)),
          (vm.Vector3(0.05, -1, 10), vm.Vector3(0.05, 1, 10)),
        ],
        ['pattern-instance-a', 'pattern-instance-a'],
      );
      expect(hit?.entity.sketchEntityId, 'pattern-instance-a');
    });
  });

  group(
      'On-device feedback fix ("the patterned circle under the cursor is not highlighted and will not select"): '
      'hitTestBodies considers patternMirrorGhostSegments', () {
    test('a Pattern/Mirror ghost segment is hit when filter.sketchPatternMirrorInstance is on', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: const [],
        patternMirrorGhostSegments: {
          'pattern-instance-a': [(vm.Vector3(0.05, -1, 10), vm.Vector3(0.05, 1, 10))],
        },
        patternMirrorSketchFeatureId: 'feature-1',
        filter: const SelectionFilterState(
          vertex: false,
          edge: false,
          face: false,
          body: false,
          sketchPatternMirrorInstance: true,
        ),
      );
      expect(
        hit?.entity,
        const SelectionEntityRef(
          kind: SelectionEntityKind.sketchPatternMirrorInstance,
          sketchFeatureId: 'feature-1',
          sketchEntityId: 'pattern-instance-a',
        ),
      );
    });

    test('a Pattern/Mirror ghost segment is never hit when filter.sketchPatternMirrorInstance is off '
        '(default) - matches SketchController.hoveredEntity\'s own mode-gated fallback', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: const [],
        patternMirrorGhostSegments: {
          'pattern-instance-a': [(vm.Vector3(0.05, -1, 10), vm.Vector3(0.05, 1, 10))],
        },
        patternMirrorSketchFeatureId: 'feature-1',
        filter: SelectionFilterState.defaults,
      );
      expect(hit, isNull);
    });
  });

  group('hitTestFaces', () {
    final triangle = (vm.Vector3(-1, -1, 10), vm.Vector3(1, -1, 10), vm.Vector3(0, 1, 10));

    test('a ray through the triangle is hit, with no radius check', () {
      final hit = hitTestFaces(straightDownZ, [triangle], [4]);
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.face, id: 4));
    });

    test('a ray that misses the triangle entirely returns null', () {
      final missRay = vm.Ray.originDirection(vm.Vector3(5, 5, 0), vm.Vector3(0, 0, 1));
      final hit = hitTestFaces(missRay, [triangle], [4]);
      expect(hit, isNull);
    });

    test('the nearer of two overlapping triangles wins', () {
      final near = (vm.Vector3(-1, -1, 5), vm.Vector3(1, -1, 5), vm.Vector3(0, 1, 5));
      final far = (vm.Vector3(-1, -1, 10), vm.Vector3(1, -1, 10), vm.Vector3(0, 1, 10));
      final hit = hitTestFaces(straightDownZ, [far, near], [1, 2]);
      expect(hit?.entity.id, 2);
    });
  });

  // Bug report ("Select Other": "a face on the back side of a cube" never
  // offered) - unlike hitTestFaces (nearest triangle only, globally),
  // hitTestAllFaces must surface every distinct face id the ray crosses.
  group('hitTestAllFaces', () {
    test('a ray straight through a box hits both its near and far face', () {
      final near = (vm.Vector3(-1, -1, 5), vm.Vector3(1, -1, 5), vm.Vector3(0, 1, 5));
      final far = (vm.Vector3(-1, -1, 10), vm.Vector3(1, -1, 10), vm.Vector3(0, 1, 10));
      final hits = hitTestAllFaces(straightDownZ, [near, far], [1, 2]);
      expect(hits.map((h) => h.entity.id), [1, 2]);
    });

    test('several triangles sharing one face id collapse to a single nearest candidate for that id', () {
      final t1 = (vm.Vector3(-1, -1, 5), vm.Vector3(1, -1, 5), vm.Vector3(0, 1, 5));
      final t2 = (vm.Vector3(-1, -1, 6), vm.Vector3(1, -1, 6), vm.Vector3(0, 1, 6));
      final hits = hitTestAllFaces(straightDownZ, [t2, t1], [9, 9]);
      expect(hits, hasLength(1));
      expect(hits.single.entity.id, 9);
      expect(hits.single.rayT, 5);
    });

    test('a ray that misses every triangle returns an empty list', () {
      final triangle = (vm.Vector3(-1, -1, 10), vm.Vector3(1, -1, 10), vm.Vector3(0, 1, 10));
      final missRay = vm.Ray.originDirection(vm.Vector3(5, 5, 0), vm.Vector3(0, 0, 1));
      expect(hitTestAllFaces(missRay, [triangle], [4]), isEmpty);
    });
  });

  group('hitTestAllCandidates: back face of a body', () {
    // A single Body whose ray crosses two distinct faces - the "solid
    // cube" case from the bug report, minus the other four faces (not
    // needed to prove the near/far pair both surface).
    BodyMeshDto boxAlongRay() => BodyMeshDto(
          bodyId: 'box',
          source: 'computed',
          mesh: MeshDto(
            vertices: const [
              [-1, -1, 5],
              [1, -1, 5],
              [0, 1, 5],
              [-1, -1, 10],
              [1, -1, 10],
              [0, 1, 10],
            ],
            normals: const [],
            triangleIndices: const [
              [0, 1, 2],
              [3, 4, 5],
            ],
            faceIds: const [1, 2],
          ),
        );

    test('both the near and far face are offered as candidates', () {
      final candidates = hitTestAllCandidates(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [boxAlongRay()],
        filter: const SelectionFilterState(vertex: false, edge: false, face: true, body: false),
      );
      expect(
        candidates.map((c) => c.entity),
        [
          const SelectionEntityRef(kind: SelectionEntityKind.face, bodyId: 'box', id: 1),
          const SelectionEntityRef(kind: SelectionEntityKind.face, bodyId: 'box', id: 2),
        ],
      );
    });

    test('body-mode still offers just one candidate for the whole body', () {
      final candidates = hitTestAllCandidates(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [boxAlongRay()],
        filter: const SelectionFilterState(vertex: false, edge: false, face: false, body: true),
      );
      expect(candidates.map((c) => c.entity), [
        const SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'box'),
      ]);
    });
  });

  group('topologyVerticesFromMesh / trianglesFromMesh', () {
    test('parses topologyVertices into Vector3s in order', () {
      final mesh = MeshDto(
        vertices: const [],
        normals: const [],
        triangleIndices: const [],
        topologyVertices: const [
          [1, 2, 3],
          [4, 5, 6],
        ],
      );
      final parsed = topologyVerticesFromMesh(mesh);
      expect(parsed, [vm.Vector3(1, 2, 3), vm.Vector3(4, 5, 6)]);
    });

    test('resolves triangleIndices into actual corner positions', () {
      final mesh = MeshDto(
        vertices: const [
          [0, 0, 0],
          [1, 0, 0],
          [0, 1, 0],
        ],
        normals: const [],
        triangleIndices: const [
          [0, 1, 2],
        ],
      );
      final parsed = trianglesFromMesh(mesh);
      expect(parsed, [(vm.Vector3(0, 0, 0), vm.Vector3(1, 0, 0), vm.Vector3(0, 1, 0))]);
    });
  });

  group('hitTestMeshEntities', () {
    test('a vertex wins over an in-radius edge when it is strictly nearer', () {
      final mesh = MeshDto(
        vertices: const [],
        normals: const [],
        triangleIndices: const [],
        topologyVertices: const [
          [0.02, 0, 10],
        ],
        topologyVertexIds: const [3],
        edges: const [0.05, -1, 10, 0.05, 1, 10],
        edgeIds: const [5],
      );
      final hit = hitTestMeshEntities(ray: straightDownZ, viewportSize: viewportSize, mesh: mesh);
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 3));
    });

    test('an exact vertex/edge tie resolves to the vertex', () {
      final mesh = MeshDto(
        vertices: const [],
        normals: const [],
        triangleIndices: const [],
        topologyVertices: const [
          [0.05, 0, 10],
        ],
        topologyVertexIds: const [3],
        edges: const [0.05, -1, 10, 0.05, 1, 10],
        edgeIds: const [5],
      );
      final hit = hitTestMeshEntities(ray: straightDownZ, viewportSize: viewportSize, mesh: mesh);
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 3));
    });

    test('a vertex within its own radius wins even when a different edge is strictly nearer', () {
      // Regression test for a real bug: a vertex sits at the shared
      // endpoint of one or more edges, so comparing raw pixel distance (the
      // old logic) meant an edge's closest point - free to slide along the
      // segment toward wherever the cursor actually is - would beat the
      // fixed vertex point for almost any cursor position off its exact
      // projected pixel. That defeated the whole purpose of vertices having
      // their own in-radius check at all: in practice a vertex could
      // (almost) never win once any edge was anywhere nearby, no matter how
      // generous its own radius was. Here the vertex (~10.8px off-ray) is
      // within kVertexSelectionHitRadiusPixels, while an unrelated edge
      // (~1.4px off-ray) is far closer in raw distance - the vertex must
      // still win because it's in-radius at all, not because it's nearer
      // than the edge (bug-fix round: kVertexSelectionHitRadiusPixels and
      // kSelectionHitRadiusPixels are now equal - see their doc comments -
      // but this priority-over-raw-distance behaviour is independent of
      // that and still needs covering).
      final mesh = MeshDto(
        vertices: const [],
        normals: const [],
        triangleIndices: const [],
        topologyVertices: const [
          [0.15, 0, 10],
        ],
        topologyVertexIds: const [3],
        edges: const [0.02, -1, 10, 0.02, 1, 10],
        edgeIds: const [5],
      );
      final hit = hitTestMeshEntities(ray: straightDownZ, viewportSize: viewportSize, mesh: mesh);
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 3));
    });

    test('a vertex with no competing edge/face nearby is hit on its own radius', () {
      // 12px off-ray at depth 10, well within kVertexSelectionHitRadiusPixels
      // (12.5px as of the bug-fix round - see its doc comment).
      final mesh = MeshDto(
        vertices: const [],
        normals: const [],
        triangleIndices: const [],
        topologyVertices: const [
          [0.166, 0, 10],
        ],
        topologyVertexIds: const [3],
      );
      final hit = hitTestMeshEntities(ray: straightDownZ, viewportSize: viewportSize, mesh: mesh);
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 3));
    });

    test('an in-radius edge wins over a far vertex', () {
      final mesh = MeshDto(
        vertices: const [],
        normals: const [],
        triangleIndices: const [],
        topologyVertices: const [
          [0.5, 0, 10],
        ],
        topologyVertexIds: const [3],
        edges: const [0.02, -1, 10, 0.02, 1, 10],
        edgeIds: const [5],
      );
      final hit = hitTestMeshEntities(ray: straightDownZ, viewportSize: viewportSize, mesh: mesh);
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.edge, id: 5));
    });

    test('falls back to the nearest intersected face when nothing is within radius', () {
      final mesh = MeshDto(
        vertices: const [
          [-1, -1, 10],
          [1, -1, 10],
          [0, 1, 10],
        ],
        normals: const [],
        triangleIndices: const [
          [0, 1, 2],
        ],
        faceIds: const [7],
        topologyVertices: const [
          [5, 5, 10],
        ],
        topologyVertexIds: const [3],
        edges: const [5, 4, 10, 5, 6, 10],
        edgeIds: const [5],
      );
      final hit = hitTestMeshEntities(ray: straightDownZ, viewportSize: viewportSize, mesh: mesh);
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.face, id: 7));
    });

    test('returns null when nothing in the mesh is near the ray or intersected by it', () {
      final mesh = MeshDto(
        vertices: const [
          [-1, -1, 10],
          [1, -1, 10],
          [0, 1, 10],
        ],
        normals: const [],
        triangleIndices: const [
          [0, 1, 2],
        ],
        faceIds: const [7],
      );
      final missRay = vm.Ray.originDirection(vm.Vector3(50, 50, 0), vm.Vector3(0, 0, 1));
      final hit = hitTestMeshEntities(ray: missRay, viewportSize: viewportSize, mesh: mesh);
      expect(hit, isNull);
    });

    group('Prompt A2: filter gating', () {
      // A mesh with a topology vertex, an edge, and a face all reachable
      // from the same ray - deliberately overlapping (as the pure
      // vertex/edge priority tests above already exercise) so turning a
      // filter off is provably the only thing that changes the result
      // (the underlying geometry never does).
      MeshDto overlappingMesh() => MeshDto(
            vertices: const [
              [-1, -1, 10],
              [1, -1, 10],
              [0, 1, 10],
            ],
            normals: const [],
            triangleIndices: const [
              [0, 1, 2],
            ],
            faceIds: const [7],
            topologyVertices: const [
              [0.02, 0, 10],
            ],
            topologyVertexIds: const [3],
            edges: const [0.05, -1, 10, 0.05, 1, 10],
            edgeIds: const [5],
          );

      test('default filter behaves exactly as before (vertex wins)', () {
        final hit = hitTestMeshEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          mesh: overlappingMesh(),
        );
        expect(hit?.entity.kind, SelectionEntityKind.vertex);
      });

      test('vertex filter off: falls through to the edge even though the vertex is nearer', () {
        final hit = hitTestMeshEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          mesh: overlappingMesh(),
          filter: const SelectionFilterState(vertex: false, edge: true, face: true, body: false),
        );
        expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.edge, id: 5));
      });

      test('vertex and edge filters off: falls through to the face', () {
        final hit = hitTestMeshEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          mesh: overlappingMesh(),
          filter: const SelectionFilterState(vertex: false, edge: false, face: true, body: false),
        );
        expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.face, id: 7));
      });

      test('every filter off: nothing is ever hit, even where geometry exists', () {
        final hit = hitTestMeshEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          mesh: overlappingMesh(),
          filter: const SelectionFilterState(vertex: false, edge: false, face: false, body: false),
        );
        expect(hit, isNull);
      });

      test('edge filter off alone does not affect vertex priority', () {
        final hit = hitTestMeshEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          mesh: overlappingMesh(),
          filter: const SelectionFilterState(vertex: true, edge: false, face: true, body: false),
        );
        expect(hit?.entity.kind, SelectionEntityKind.vertex);
      });

      test('face filter off: a would-be face fallback instead returns null', () {
        final mesh = MeshDto(
          vertices: const [
            [-1, -1, 10],
            [1, -1, 10],
            [0, 1, 10],
          ],
          normals: const [],
          triangleIndices: const [
            [0, 1, 2],
          ],
          faceIds: const [7],
        );
        final hit = hitTestMeshEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          mesh: mesh,
          filter: const SelectionFilterState(vertex: true, edge: true, face: false, body: false),
        );
        expect(hit, isNull);
      });
    });
  });

  group('vertexPositionForId', () {
    test('returns the position of the matching topology vertex', () {
      final mesh = MeshDto(
        vertices: const [],
        normals: const [],
        triangleIndices: const [],
        topologyVertices: const [
          [1, 2, 3],
          [4, 5, 6],
        ],
        topologyVertexIds: const [10, 20],
      );
      expect(vertexPositionForId(mesh, 20), vm.Vector3(4, 5, 6));
    });

    test('returns null when the id is not present', () {
      final mesh = MeshDto(
        vertices: const [],
        normals: const [],
        triangleIndices: const [],
        topologyVertices: const [
          [1, 2, 3],
        ],
        topologyVertexIds: const [10],
      );
      expect(vertexPositionForId(mesh, 99), isNull);
    });
  });

  group('edgeSegmentsForId', () {
    test('returns every segment sharing the given edge id, in order', () {
      // Simulates one curved edge sampled into two segments sharing id 5,
      // plus an unrelated straight edge with id 6.
      final mesh = MeshDto(
        vertices: const [],
        normals: const [],
        triangleIndices: const [],
        edges: const [
          0, 0, 0, 1, 0, 0, // segment 0, id 5
          1, 0, 0, 2, 0, 0, // segment 1, id 5
          0, 1, 0, 0, 2, 0, // segment 2, id 6
        ],
        edgeIds: const [5, 5, 6],
      );
      final segments = edgeSegmentsForId(mesh, 5);
      expect(segments, [
        (vm.Vector3(0, 0, 0), vm.Vector3(1, 0, 0)),
        (vm.Vector3(1, 0, 0), vm.Vector3(2, 0, 0)),
      ]);
    });

    test('returns an empty list when the id is not present', () {
      final mesh = MeshDto(
        vertices: const [],
        normals: const [],
        triangleIndices: const [],
        edges: const [0, 0, 0, 1, 0, 0],
        edgeIds: const [5],
      );
      expect(edgeSegmentsForId(mesh, 99), isEmpty);
    });
  });

  group('faceTrianglesForId', () {
    test('returns every triangle sharing the given face id, in order', () {
      // Simulates one OCCT face tessellated into two triangles sharing id 2,
      // plus an unrelated triangle with id 3.
      final mesh = MeshDto(
        vertices: const [
          [0, 0, 0],
          [1, 0, 0],
          [0, 1, 0],
          [1, 1, 0],
          [5, 5, 5],
          [6, 5, 5],
          [5, 6, 5],
        ],
        normals: const [],
        triangleIndices: const [
          [0, 1, 2],
          [1, 3, 2],
          [4, 5, 6],
        ],
        faceIds: const [2, 2, 3],
      );
      final triangles = faceTrianglesForId(mesh, 2);
      expect(triangles, [
        (vm.Vector3(0, 0, 0), vm.Vector3(1, 0, 0), vm.Vector3(0, 1, 0)),
        (vm.Vector3(1, 0, 0), vm.Vector3(1, 1, 0), vm.Vector3(0, 1, 0)),
      ]);
    });

    test('returns an empty list when the id is not present', () {
      final mesh = MeshDto(
        vertices: const [
          [0, 0, 0],
          [1, 0, 0],
          [0, 1, 0],
        ],
        normals: const [],
        triangleIndices: const [
          [0, 1, 2],
        ],
        faceIds: const [2],
      );
      expect(faceTrianglesForId(mesh, 99), isEmpty);
    });
  });

  group('Prompt A3: hitTestBodies', () {
    // Two independent boxes at different depths along the same ray, each
    // with a topology vertex, an edge, and a face - lets every priority
    // rule be exercised across bodies, not just within one.
    //
    // `nearBody`'s vertex/edge offset (0.01) is deliberately much smaller
    // than `farBody`'s (0.06) so `nearBody` unambiguously wins the
    // *pixel*-distance comparison `hitTestVertices`/`hitTestEdges` actually
    // use - depth alone does NOT decide this: `_worldUnitsPerPixelAtDepth`
    // scales with depth, so the *same* world-space offset maps to a
    // *larger* pixel distance at `nearBody`'s closer depth (a fixed-size
    // offset looks bigger the closer it is to the camera - the reason two
    // equal offsets would actually have made `farBody` win here, not
    // `nearBody`).
    BodyMeshDto nearBody() => BodyMeshDto(
          bodyId: 'near',
          source: 'computed',
          mesh: MeshDto(
            vertices: const [
              [-1, -1, 5],
              [1, -1, 5],
              [0, 1, 5],
            ],
            normals: const [],
            triangleIndices: const [
              [0, 1, 2],
            ],
            faceIds: const [7],
            topologyVertices: const [
              [0.01, 0, 5],
            ],
            topologyVertexIds: const [3],
            edges: const [0.01, -1, 5, 0.01, 1, 5],
            edgeIds: const [5],
          ),
        );

    BodyMeshDto farBody() => BodyMeshDto(
          bodyId: 'far',
          source: 'computed',
          mesh: MeshDto(
            vertices: const [
              [-1, -1, 10],
              [1, -1, 10],
              [0, 1, 10],
            ],
            normals: const [],
            triangleIndices: const [
              [0, 1, 2],
            ],
            faceIds: const [7],
            topologyVertices: const [
              [0.06, 0, 10],
            ],
            topologyVertexIds: const [3],
            edges: const [0.06, -1, 10, 0.06, 1, 10],
            edgeIds: const [5],
          ),
        );

    test('a vertex hit is tagged with its owning body id', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [nearBody(), farBody()],
      );
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.vertex, bodyId: 'near', id: 3));
    });

    test('same local id (3) on two different bodies does not collide - order in the list is irrelevant', () {
      // Both bodies' vertex is id 3 - exactly the "ids are only body-local"
      // scenario SelectionEntityRef.bodyId exists to disambiguate. Listing
      // farBody first proves the winner is genuinely decided by the
      // pixel-distance comparison, not by list position.
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [farBody(), nearBody()],
      );
      expect(hit?.entity.bodyId, 'near');
      expect(hit?.entity.id, 3);
    });

    test('an edge hit (vertex filtered off) is tagged with its owning body id', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [nearBody(), farBody()],
        filter: const SelectionFilterState(vertex: false, edge: true, face: true, body: false),
      );
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: 'near', id: 5));
    });

    test('a plain face hit (vertex/edge off, body off) is tagged with its owning body id', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [nearBody(), farBody()],
        filter: const SelectionFilterState(vertex: false, edge: false, face: true, body: false),
      );
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.face, bodyId: 'near', id: 7));
    });

    test('body filter on: a face hit resolves to the owning body, not the face', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [nearBody(), farBody()],
        filter: const SelectionFilterState(vertex: false, edge: false, face: false, body: true),
      );
      expect(hit?.entity, const SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'near'));
    });

    test('body filter takes precedence over face filter when both are on', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [nearBody(), farBody()],
        filter: const SelectionFilterState(vertex: false, edge: false, face: true, body: true),
      );
      expect(hit?.entity.kind, SelectionEntityKind.body);
    });

    test('body filter on but nothing intersected returns null', () {
      final missRay = vm.Ray.originDirection(vm.Vector3(50, 50, 0), vm.Vector3(0, 0, 1));
      final hit = hitTestBodies(
        ray: missRay,
        viewportSize: viewportSize,
        bodies: [nearBody(), farBody()],
        filter: const SelectionFilterState(vertex: false, edge: false, face: false, body: true),
      );
      expect(hit, isNull);
    });

    test('vertex priority still applies across bodies even with body filter on', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [nearBody(), farBody()],
        filter: const SelectionFilterState(vertex: true, edge: true, face: true, body: true),
      );
      // The near body's vertex is in range and wins outright, same
      // vertex-over-everything priority hitTestMeshEntities already has.
      expect(hit?.entity.kind, SelectionEntityKind.vertex);
      expect(hit?.entity.bodyId, 'near');
    });

    test('empty bodies list returns null', () {
      final hit = hitTestBodies(ray: straightDownZ, viewportSize: viewportSize, bodies: const []);
      expect(hit, isNull);
    });
  });

  group('on-device feedback: facesOccludeOtherHits (picking edges/vertices through shaded faces)', () {
    // A single body: a face at z=5, and a topology vertex/edge at z=10 -
    // *behind* that face along the ray, but still within screen-space pixel
    // radius of it (the same 0.06 offset `farBody()` above already proves is
    // in-range at z=10), so hitTestVertices/hitTestEdges' own purely
    // screen-space test would pick it in preference to the nearer face with
    // no depth awareness at all - exactly the reported bug.
    BodyMeshDto occludingBody() => BodyMeshDto(
          bodyId: 'occluding',
          source: 'computed',
          mesh: MeshDto(
            vertices: const [
              [-1, -1, 5],
              [1, -1, 5],
              [0, 1, 5],
            ],
            normals: const [],
            triangleIndices: const [
              [0, 1, 2],
            ],
            faceIds: const [7],
            topologyVertices: const [
              [0.06, 0, 10],
            ],
            topologyVertexIds: const [3],
            edges: const [0.06, -1, 10, 0.06, 1, 10],
            edgeIds: const [5],
          ),
        );

    test('default (facesOccludeOtherHits: false) keeps the old reach-through behavior - no regression', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingBody()],
      );
      expect(hit?.entity.kind, SelectionEntityKind.vertex);
    });

    test('facesOccludeOtherHits: true rejects a vertex behind the nearest face, falling through to it', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingBody()],
        filter: const SelectionFilterState(vertex: true, edge: true, face: true, body: false),
        facesOccludeOtherHits: true,
      );
      expect(hit?.entity.kind, SelectionEntityKind.face);
      expect(hit?.entity.id, 7);
    });

    test('facesOccludeOtherHits: true rejects an edge behind the nearest face, falling through to it', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingBody()],
        filter: const SelectionFilterState(vertex: false, edge: true, face: true, body: false),
        facesOccludeOtherHits: true,
      );
      expect(hit?.entity.kind, SelectionEntityKind.face);
    });

    test('facesOccludeOtherHits: true with no face fallback available (face filtered off) returns null', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingBody()],
        filter: const SelectionFilterState(vertex: true, edge: true, face: false, body: false),
        facesOccludeOtherHits: true,
      );
      expect(hit, isNull);
    });

    test('a vertex essentially coplanar with the nearest face (within tolerance) is not falsely occluded', () {
      final coplanarBody = BodyMeshDto(
        bodyId: 'coplanar',
        source: 'computed',
        mesh: MeshDto(
          vertices: const [
            [-1, -1, 5],
            [1, -1, 5],
            [0, 1, 5],
          ],
          normals: const [],
          triangleIndices: const [
            [0, 1, 2],
          ],
          faceIds: const [7],
          topologyVertices: const [
            [0.01, 0, 5], // same depth as the face itself - e.g. a Sketch drawn directly on it
          ],
          topologyVertexIds: const [3],
          edges: const [],
          edgeIds: const [],
        ),
      );
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [coplanarBody],
        filter: const SelectionFilterState(vertex: true, edge: true, face: true, body: false),
        facesOccludeOtherHits: true,
      );
      expect(hit?.entity.kind, SelectionEntityKind.vertex);
    });
  });

  group('bug report 2026-12-16: a concave edge (inside of an L) is not hidden by the faces it bounds', () {
    // A V-groove seen from the camera at the origin looking down +Z: the groove's floor edge (id 4) runs along Y at x=0.06, z=10,
    // and its two faces rise towards the camera (to z=8 at x=-2 and x=2.06). The ray meets face 0 at z~9.94, about 0.06 in front of
    // the edge - three times kFaceOcclusionEpsilon - while the edge is ~4.3 px off the cursor (0.06 / 0.0138 world units per px at z=10).
    BodyMeshDto groove({List<List<int>> faceEdgeIds = const [[4], [4]]}) => BodyMeshDto(
          bodyId: 'groove',
          source: 'computed',
          mesh: MeshDto(
            vertices: const [
              [0.06, -1, 10],
              [0.06, 1, 10],
              [-2, 1, 8],
              [-2, -1, 8],
              [2.06, 1, 8],
              [2.06, -1, 8],
            ],
            normals: const [],
            triangleIndices: const [
              [0, 1, 2],
              [0, 2, 3],
              [0, 4, 1],
              [0, 5, 4],
            ],
            faceIds: const [0, 0, 1, 1],
            faceEdgeIds: faceEdgeIds,
            topologyVertices: const [],
            topologyVertexIds: const [],
            edges: const [0.06, -1, 10, 0.06, 1, 10],
            edgeIds: const [4],
          ),
        );

    test('the groove edge is picked, not the face in front of it (Fillet\'s filter: edge and face)', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [groove()],
        filter: const SelectionFilterState(vertex: false, edge: true, face: true, body: false),
        facesOccludeOtherHits: true,
      );
      expect(hit?.entity.kind, SelectionEntityKind.edge);
      expect(hit?.entity.id, 4);
      expect(hit?.entity.bodyId, 'groove');
    });

    test('an edge the nearest face bounds but which is behind it stays hidden (the back of a cylinder\'s bottom circle)', () {
      // Review of the fix: a curved face can both bound an edge and hide it (a cylinder's side face and the far half of its bottom
      // circle). Here face 0 is a sheet at z=5 over the cursor and also lists edge 4 (at z=10, behind it) on its boundary: the edge's
      // own sight line still meets the sheet first, so the face wins.
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [
          BodyMeshDto(
            bodyId: 'wrap',
            source: 'computed',
            mesh: MeshDto(
              vertices: const [
                [-1, -1, 5],
                [1, -1, 5],
                [0, 1, 5],
              ],
              normals: const [],
              triangleIndices: const [
                [0, 1, 2],
              ],
              faceIds: const [0],
              faceEdgeIds: const [
                [4],
              ],
              topologyVertices: const [],
              topologyVertexIds: const [],
              edges: const [0.06, -1, 10, 0.06, 1, 10],
              edgeIds: const [4],
            ),
          ),
        ],
        filter: const SelectionFilterState(vertex: false, edge: true, face: true, body: false),
        facesOccludeOtherHits: true,
      );
      expect(hit?.entity.kind, SelectionEntityKind.face);
    });

    test('an edge the nearest face does not bound is still hidden by it (no regression)', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [groove(faceEdgeIds: const [[9], [9]])],
        filter: const SelectionFilterState(vertex: false, edge: true, face: true, body: false),
        facesOccludeOtherHits: true,
      );
      expect(hit?.entity.kind, SelectionEntityKind.face);
    });
  });

  group('Bug fix (on-device feedback: "when editing a sketch, the entities in that sketch should be '
      'visible, selectable... it shouldn\'t be obscured or restricted by bodies"): activeSketchFeatureId', () {
    // Mirrors occludingBody() above: a face at z=5, with a Sketch Point (not
    // Body geometry) behind it at z=10, in pixel range.
    BodyMeshDto occludingFaceOnly() => BodyMeshDto(
          bodyId: 'occluding',
          source: 'computed',
          mesh: MeshDto(
            vertices: const [
              [-1, -1, 5],
              [1, -1, 5],
              [0, 1, 5],
            ],
            normals: const [],
            triangleIndices: const [
              [0, 1, 2],
            ],
            faceIds: const [7],
            topologyVertices: const [],
            topologyVertexIds: const [],
            edges: const [],
            edgeIds: const [],
          ),
        );
    final sketchBehindFace = {
      'sketch-feature-1': SketchGeometry3D(
        lineSegments: const [],
        lineIds: const [],
        points: [vm.Vector3(0.06, 0, 10)],
        pointIds: const ['point-a'],
        circlePolygons: const [],
        circleIds: const [],
      ),
    };

    test('with no activeSketchFeatureId, a Sketch Point behind the nearest face is occluded like a Body '
        'vertex would be - no regression', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingFaceOnly()],
        sketchGeometries: sketchBehindFace,
        filter: const SelectionFilterState(vertex: true, edge: true, face: true, body: false),
        facesOccludeOtherHits: true,
      );
      expect(hit?.entity.kind, SelectionEntityKind.face);
    });

    test('activeSketchFeatureId matching the Sketch Point\'s own Feature id exempts it from occlusion', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingFaceOnly()],
        sketchGeometries: sketchBehindFace,
        filter: const SelectionFilterState(vertex: true, edge: true, face: true, body: false),
        facesOccludeOtherHits: true,
        activeSketchFeatureId: 'sketch-feature-1',
      );
      expect(hit?.entity.kind, SelectionEntityKind.sketchPoint);
      expect(hit?.entity.sketchFeatureId, 'sketch-feature-1');
    });

    test('activeSketchFeatureId naming a *different* Sketch does not exempt this one - only the named '
        'Sketch is unblockable, not every Sketch', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingFaceOnly()],
        sketchGeometries: sketchBehindFace,
        filter: const SelectionFilterState(vertex: true, edge: true, face: true, body: false),
        facesOccludeOtherHits: true,
        activeSketchFeatureId: 'some-other-sketch',
      );
      expect(hit?.entity.kind, SelectionEntityKind.face);
    });

    test("occludeOtherSketches: a face in front hides another sketch's Point though the filter takes no face", () {
      HoverHit? pick({required bool occlude, String active = 'some-other-sketch'}) => hitTestBodies(
            ray: straightDownZ,
            viewportSize: viewportSize,
            bodies: [occludingFaceOnly()],
            sketchGeometries: sketchBehindFace,
            filter: const SelectionFilterState(vertex: true, edge: true, face: false, body: false),
            facesOccludeOtherHits: true,
            activeSketchFeatureId: active,
            occludeOtherSketches: occlude,
          );
      expect(pick(occlude: false)?.entity.kind, SelectionEntityKind.sketchPoint);
      expect(pick(occlude: true), isNull);
      expect(pick(occlude: true, active: 'sketch-feature-1')?.entity.kind, SelectionEntityKind.sketchPoint);
    });

    test("occludeOtherSketches: another sketch's hidden Point does not take the pick from one in view", () {
      // The hidden Point is 4 px from the cursor; a second sketch's Point in front of the face is 9 px from it.
      final inFront = vm.Vector3(0.05, 0, 4);
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingFaceOnly()],
        sketchGeometries: {
          ...sketchBehindFace,
          'in-front': SketchGeometry3D(lineSegments: const [], lineIds: const [], points: [inFront], pointIds: const ['seen'], circlePolygons: const [], circleIds: const []),
        },
        filter: const SelectionFilterState(vertex: true, edge: true, face: false, body: false),
        facesOccludeOtherHits: true,
        occludeOtherSketches: true,
      );
      expect(hit?.entity.sketchEntityId, 'seen');
    });

    test('a Body vertex is still occluded even when activeSketchFeatureId is set - only Sketch entities '
        'in the named Sketch are exempt, Bodies never are', () {
      final occludingWithVertex = BodyMeshDto(
        bodyId: 'occluding',
        source: 'computed',
        mesh: MeshDto(
          vertices: const [
            [-1, -1, 5],
            [1, -1, 5],
            [0, 1, 5],
          ],
          normals: const [],
          triangleIndices: const [
            [0, 1, 2],
          ],
          faceIds: const [7],
          topologyVertices: const [
            [0.06, 0, 10],
          ],
          topologyVertexIds: const [3],
          edges: const [],
          edgeIds: const [],
        ),
      );
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingWithVertex],
        filter: const SelectionFilterState(vertex: true, edge: true, face: true, body: false),
        facesOccludeOtherHits: true,
        activeSketchFeatureId: 'sketch-feature-1',
      );
      expect(hit?.entity.kind, SelectionEntityKind.face);
    });

    test(
        'bug report ("if a sweep path line exists entirely within a body it cannot be selected"): with no '
        'activeSketchFeatureId, a sketch-only filter (no face/body of its own) still exempts a Sketch Point '
        'the filter itself solicits - matches e.g. the Sweep path picker, which never sets '
        'activeSketchFeatureId at all', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingFaceOnly()],
        sketchGeometries: sketchBehindFace,
        filter: const SelectionFilterState(
          vertex: false,
          edge: false,
          face: false,
          body: false,
          sketchPoint: true,
        ),
        facesOccludeOtherHits: true,
      );
      expect(hit?.entity.kind, SelectionEntityKind.sketchPoint);
      expect(hit?.entity.sketchFeatureId, 'sketch-feature-1');
    });

    test(
        'bug report follow-up: a filter that also accepts a Body/face pick (e.g. Split\'s curve-or-face '
        'picker) keeps occluding a farther sketch entity behind the nearer face - the sketch-only exemption '
        'above only applies when the filter offers no Body/face outcome to fall back to', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [occludingFaceOnly()],
        sketchGeometries: sketchBehindFace,
        filter: const SelectionFilterState(
          vertex: false,
          edge: false,
          face: true,
          body: false,
          sketchPoint: true,
        ),
        facesOccludeOtherHits: true,
      );
      expect(hit?.entity.kind, SelectionEntityKind.face);
    });
  });

  group('Prompt C1: hitTestBodies with sketchGeometries', () {
    // A lone Sketch Point/Line, no Body geometry at all - the "bare Sketch,
    // no Extrude yet" case _recomputeHover's own fix (see part_viewport.dart)
    // exists for.
    final sketchGeometries = {
      'sketch-feature-1': SketchGeometry3D(
        lineSegments: const [],
        lineIds: const [],
        points: [vm.Vector3(0.05, 0, 10)],
        pointIds: const ['point-a'],
        circlePolygons: const [],
        circleIds: const [],
      ),
    };

    test('a Sketch Point is pickable with an empty bodies list', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: const [],
        sketchGeometries: sketchGeometries,
      );
      expect(
        hit?.entity,
        const SelectionEntityRef(
          kind: SelectionEntityKind.sketchPoint,
          sketchFeatureId: 'sketch-feature-1',
          sketchEntityId: 'point-a',
        ),
      );
    });

    test('sketchPoint filter off excludes it even though nothing else is in range', () {
      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: const [],
        sketchGeometries: sketchGeometries,
        filter: const SelectionFilterState(
          vertex: true,
          edge: true,
          face: true,
          body: false,
          sketchPoint: false,
          sketchLine: false,
        ),
      );
      expect(hit, isNull);
    });

    test('a Sketch Point ties with a Body Vertex at the same pixel distance - nearer one wins', () {
      // Confirms the priority design this prompt settled on: Sketch Point
      // and Body Vertex share one tier, decided by pixel distance like any
      // other same-tier comparison - not "Sketch always wins" or "Body
      // always wins" outright.
      final bodyVertexCloser = BodyMeshDto(
        bodyId: 'b1',
        source: 'computed',
        mesh: MeshDto(
          vertices: const [
            [-1, -1, 10],
            [1, -1, 10],
            [0, 1, 10],
          ],
          normals: const [],
          triangleIndices: const [
            [0, 1, 2],
          ],
          faceIds: const [7],
          topologyVertices: const [
            [0.01, 0, 10],
          ],
          topologyVertexIds: const [3],
          edges: const [],
          edgeIds: const [],
        ),
      );

      final hit = hitTestBodies(
        ray: straightDownZ,
        viewportSize: viewportSize,
        bodies: [bodyVertexCloser],
        sketchGeometries: sketchGeometries, // Sketch Point sits at x=0.05.
      );
      // 0.01 (body vertex) is closer to the ray than 0.05 (sketch point).
      expect(hit?.entity.kind, SelectionEntityKind.vertex);
      expect(hit?.entity.bodyId, 'b1');
    });
  });

  group('SelectionEntityRef equality', () {
    test('two sketchPoint refs with the same fields are equal', () {
      const a = SelectionEntityRef(
        kind: SelectionEntityKind.sketchPoint,
        sketchFeatureId: 'f1',
        sketchEntityId: 'p1',
      );
      const b = SelectionEntityRef(
        kind: SelectionEntityKind.sketchPoint,
        sketchFeatureId: 'f1',
        sketchEntityId: 'p1',
      );
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('a sketchPoint and sketchLine ref with the same feature/entity ids are not equal', () {
      const point = SelectionEntityRef(
        kind: SelectionEntityKind.sketchPoint,
        sketchFeatureId: 'f1',
        sketchEntityId: 'x1',
      );
      const line = SelectionEntityRef(
        kind: SelectionEntityKind.sketchLine,
        sketchFeatureId: 'f1',
        sketchEntityId: 'x1',
      );
      expect(point, isNot(line));
    });

    test('a mesh-kind ref and a sketch-kind ref never collide despite shared defaults', () {
      const vertex = SelectionEntityRef(kind: SelectionEntityKind.vertex, id: 0);
      const sketchPoint = SelectionEntityRef(kind: SelectionEntityKind.sketchPoint);
      expect(vertex, isNot(sketchPoint));
    });

    test('C5: two referencePlane refs naming the same plane are equal', () {
      const a = SelectionEntityRef(
        kind: SelectionEntityKind.referencePlane,
        referencePlaneKind: ReferencePlaneKind.xy,
      );
      const b = SelectionEntityRef(
        kind: SelectionEntityKind.referencePlane,
        referencePlaneKind: ReferencePlaneKind.xy,
      );
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('C5: referencePlane refs naming different planes are not equal', () {
      const xy = SelectionEntityRef(
        kind: SelectionEntityKind.referencePlane,
        referencePlaneKind: ReferencePlaneKind.xy,
      );
      const xz = SelectionEntityRef(
        kind: SelectionEntityKind.referencePlane,
        referencePlaneKind: ReferencePlaneKind.xz,
      );
      expect(xy, isNot(xz));
    });

    test('C5: two createPlane refs naming the same Feature id are equal', () {
      const a = SelectionEntityRef(kind: SelectionEntityKind.createPlane, planeFeatureId: 'plane-1');
      const b = SelectionEntityRef(kind: SelectionEntityKind.createPlane, planeFeatureId: 'plane-1');
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('C5: a referencePlane ref and a createPlane ref never collide despite shared defaults', () {
      const plane = SelectionEntityRef(
        kind: SelectionEntityKind.referencePlane,
        referencePlaneKind: ReferencePlaneKind.xy,
      );
      const createPlane = SelectionEntityRef(kind: SelectionEntityKind.createPlane);
      expect(plane, isNot(createPlane));
    });

    test('Assembly support Phase 4: two component refs naming the same occurrenceId are equal', () {
      const a = SelectionEntityRef(kind: SelectionEntityKind.component, occurrenceId: 'occ-1');
      const b = SelectionEntityRef(kind: SelectionEntityKind.component, occurrenceId: 'occ-1');
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('Assembly support Phase 4: two component refs with different occurrenceId are not equal', () {
      const a = SelectionEntityRef(kind: SelectionEntityKind.component, occurrenceId: 'occ-1');
      const b = SelectionEntityRef(kind: SelectionEntityKind.component, occurrenceId: 'occ-2');
      expect(a, isNot(b));
    });

    test(
      'Phase 6a: two face refs with identical bodyId/id but different occurrenceId are not equal - the exact '
      'ambiguity occurrence-attributed selection exists to resolve',
      () {
        const onFirstOccurrence = SelectionEntityRef(
          kind: SelectionEntityKind.face,
          bodyId: 'b1',
          id: 7,
          occurrenceId: 'occ-1',
        );
        const onSecondOccurrence = SelectionEntityRef(
          kind: SelectionEntityKind.face,
          bodyId: 'b1',
          id: 7,
          occurrenceId: 'occ-2',
        );
        expect(onFirstOccurrence, isNot(onSecondOccurrence));
        // ...but identical in every field, including occurrenceId, is still
        // equal - occurrenceId behaves exactly like every other field here.
        const onFirstOccurrenceAgain = SelectionEntityRef(
          kind: SelectionEntityKind.face,
          bodyId: 'b1',
          id: 7,
          occurrenceId: 'occ-1',
        );
        expect(onFirstOccurrence, onFirstOccurrenceAgain);
        expect(onFirstOccurrence.hashCode, onFirstOccurrenceAgain.hashCode);
      },
    );
  });

  // Assembly support Phase 4 (`docs/assembly-scope.md` §3): [hitTestBodies]'
  // whole-Occurrence-instance sibling - a coarser hit test reporting one
  // [SelectionEntityKind.component] hit per placed instance rather than any
  // sub-entity within it.
  group('hitTestComponentInstances', () {
    // A single triangle in the target Part's own local space, at local
    // z=0 - translated into world space by each instance's own
    // worldTransform below, exactly like [matrix4FromRigidTransform]'s own
    // tests exercise that placement math directly.
    AssemblyBodyGeometryDto partGeometry(String partId) => AssemblyBodyGeometryDto(
          partId: partId,
          bodies: [
            BodyMeshDto(
              bodyId: 'b1',
              source: 'computed',
              mesh: MeshDto(
                vertices: const [
                  [-1, -1, 0],
                  [1, -1, 0],
                  [0, 1, 0],
                ],
                normals: const [],
                triangleIndices: const [
                  [0, 1, 2],
                ],
                faceIds: const [1],
              ),
            ),
          ],
        );

    RigidTransformDto translatedZ(double z) => RigidTransformDto(
          translation: [0, 0, z],
          rotationAxis: [0, 0, 0],
          rotationAngleDegrees: 0,
        );

    test('a ray through a selectable instance reports a component hit at the instance\'s own occurrencePath', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1'],
        partId: 'partB',
        worldTransform: translatedZ(5),
      );
      final hit = hitTestComponentInstances(
        ray: straightDownZ,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {'occ-1'},
      );
      expect(hit, isNotNull);
      expect(hit!.entity, const SelectionEntityRef(kind: SelectionEntityKind.component, occurrenceId: 'occ-1'));
      expect(hit.rayT, closeTo(5, 1e-9));
    });

    test('an instance outside selectableOccurrencePaths is excluded entirely, not just deprioritized', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1'],
        partId: 'partB',
        worldTransform: translatedZ(5),
      );
      final hit = hitTestComponentInstances(
        ray: straightDownZ,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {},
      );
      expect(hit, isNull);
    });

    test('an empty occurrencePath (the root Part\'s own content) is always skipped', () {
      final rootInstance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const [],
        partId: 'root',
        worldTransform: translatedZ(0),
      );
      final hit = hitTestComponentInstances(
        ray: straightDownZ,
        instances: [rootInstance],
        geometry: [partGeometry('root')],
        selectableOccurrencePaths: const {''},
      );
      expect(hit, isNull);
    });

    test('the nearer of two selectable instances wins, by rayT', () {
      final near = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-near'],
        partId: 'partB',
        worldTransform: translatedZ(3),
      );
      final far = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-far'],
        partId: 'partB',
        worldTransform: translatedZ(8),
      );
      final hit = hitTestComponentInstances(
        ray: straightDownZ,
        instances: [far, near],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {'occ-near', 'occ-far'},
      );
      expect(hit, isNotNull);
      expect(hit!.entity.occurrenceId, 'occ-near');
      expect(hit.rayT, closeTo(3, 1e-9));
    });

    test('a nested occurrencePath is joined with "/" for both the selectable-set key and the hit\'s own occurrenceId', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1', 'occ-2'],
        partId: 'partB',
        worldTransform: translatedZ(5),
      );
      final hit = hitTestComponentInstances(
        ray: straightDownZ,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {'occ-1/occ-2'},
      );
      expect(hit, isNotNull);
      expect(hit!.entity.occurrenceId, 'occ-1/occ-2');
    });

    test('a ray missing every instance entirely returns null', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1'],
        partId: 'partB',
        worldTransform: translatedZ(-5), // behind the ray's origin - never intersects.
      );
      final hit = hitTestComponentInstances(
        ray: straightDownZ,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {'occ-1'},
      );
      expect(hit, isNull);
    });
  });

  // Assembly support Phase 6a (`docs/assembly-scope.md` §3,
  // "occurrence-attributed selection"): [hitTestComponentInstances]'s
  // fine-grained sibling - a vertex/edge/face/body hit on placed
  // Occurrence-instance geometry, tagged with which Occurrence it came
  // from (not just a whole-component hit).
  group('hitTestComponentInstanceEntities', () {
    // A single triangle plus one topology vertex/edge, all in the target
    // Part's own local space - the vertex/edge sit 0.01 off the ray's own
    // axis (mirrors [nearBody]'s identical convention above), translated
    // into world space by each instance's own worldTransform below.
    AssemblyBodyGeometryDto partGeometry(String partId) => AssemblyBodyGeometryDto(
          partId: partId,
          bodies: [
            BodyMeshDto(
              bodyId: 'b1',
              source: 'computed',
              mesh: MeshDto(
                vertices: const [
                  [-1, -1, 0],
                  [1, -1, 0],
                  [0, 1, 0],
                ],
                normals: const [],
                triangleIndices: const [
                  [0, 1, 2],
                ],
                faceIds: const [7],
                topologyVertices: const [
                  [0.01, 0, 0],
                ],
                topologyVertexIds: const [3],
                edges: const [0.01, -1, 0, 0.01, 1, 0],
                edgeIds: const [5],
              ),
            ),
          ],
        );

    RigidTransformDto translatedZ(double z) => RigidTransformDto(
          translation: [0, 0, z],
          rotationAxis: [0, 0, 0],
          rotationAngleDegrees: 0,
        );

    // Bug report 2026-10-14, item 5: mate authoring picks on placed instances
    // through this function, which chose vertex/edge purely by screen-space
    // distance and never compared depth with the nearest face.
    group('face occlusion (item 5)', () {
      AssemblyBodyGeometryDto plainFace(String partId) => AssemblyBodyGeometryDto(
            partId: partId,
            bodies: [
              BodyMeshDto(
                bodyId: 'front',
                source: 'computed',
                mesh: MeshDto(
                  vertices: const [
                    [-1, -1, 0],
                    [1, -1, 0],
                    [0, 1, 0],
                  ],
                  normals: const [],
                  triangleIndices: const [
                    [0, 1, 2],
                  ],
                  faceIds: const [11],
                ),
              ),
            ],
          );

      // A face at local z=0 plus a topology vertex 2 units BEHIND it (further
      // along the ray) that projects almost exactly onto the cursor.
      AssemblyBodyGeometryDto faceWithFarVertex(String partId) => AssemblyBodyGeometryDto(
            partId: partId,
            bodies: [
              BodyMeshDto(
                bodyId: 'b1',
                source: 'computed',
                mesh: MeshDto(
                  vertices: const [
                    [-1, -1, 0],
                    [1, -1, 0],
                    [0, 1, 0],
                  ],
                  normals: const [],
                  triangleIndices: const [
                    [0, 1, 2],
                  ],
                  faceIds: const [7],
                  topologyVertices: const [
                    [0.01, 0, 2],
                  ],
                  topologyVertexIds: const [3],
                ),
              ),
            ],
          );

      AssemblyOccurrenceInstanceDto at(String occ, String partId, double z) =>
          AssemblyOccurrenceInstanceDto(occurrencePath: [occ], partId: partId, worldTransform: translatedZ(z));

      test('stacked instances: the front face wins over a back instance\'s vertex near the cursor', () {
        final hit = hitTestComponentInstanceEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          instances: [at('front', 'partFront', 3), at('back', 'partBack', 8)],
          geometry: [plainFace('partFront'), partGeometry('partBack')],
          selectableOccurrencePaths: const {'front', 'back'},
          facesOccludeOtherHits: true,
        );
        expect(hit?.entity.kind, SelectionEntityKind.face);
        expect(hit?.entity.occurrenceId, 'front');
        expect(hit?.rayT, closeTo(3, 1e-9));
      });

      test('same instance: a vertex on the far side of its own face is occluded', () {
        final hit = hitTestComponentInstanceEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          instances: [at('occ-1', 'partA', 1)],
          geometry: [faceWithFarVertex('partA')],
          selectableOccurrencePaths: const {'occ-1'},
          facesOccludeOtherHits: true,
        );
        expect(hit?.entity.kind, SelectionEntityKind.face);
        expect(hit?.entity.id, 7);
      });

      test('wireframe (facesOccludeOtherHits: false) keeps the old behaviour: the far vertex wins', () {
        final hit = hitTestComponentInstanceEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          instances: [at('occ-1', 'partA', 1)],
          geometry: [faceWithFarVertex('partA')],
          selectableOccurrencePaths: const {'occ-1'},
        );
        expect(hit?.entity.kind, SelectionEntityKind.vertex);
        expect(hit?.entity.id, 3);
      });

      test('a non-selectable instance in front still blocks picks on the part behind it', () {
        final hit = hitTestComponentInstanceEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          instances: [at('front', 'partFront', 3), at('back', 'partBack', 8)],
          geometry: [plainFace('partFront'), partGeometry('partBack')],
          selectableOccurrencePaths: const {'back'},
          facesOccludeOtherHits: true,
        );
        expect(hit, isNull);
      });

      test('a selectable vertex/edge in FRONT of a face is still picked', () {
        // The vertex sits at z=5, the face behind it at z=8.
        final hit = hitTestComponentInstanceEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          instances: [at('near', 'partNear', 5), at('far', 'partFar', 8)],
          geometry: [partGeometry('partNear'), plainFace('partFar')],
          selectableOccurrencePaths: const {'near', 'far'},
          facesOccludeOtherHits: true,
        );
        expect(hit?.entity.kind, SelectionEntityKind.vertex);
        expect(hit?.entity.occurrenceId, 'near');
      });
    });

    test('a vertex hit on a placed instance carries occurrenceId alongside bodyId/id', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1'],
        partId: 'partB',
        worldTransform: translatedZ(5),
      );
      final hit = hitTestComponentInstanceEntities(
        ray: straightDownZ,
        viewportSize: viewportSize,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {'occ-1'},
      );
      expect(
        hit?.entity,
        const SelectionEntityRef(kind: SelectionEntityKind.vertex, bodyId: 'b1', id: 3, occurrenceId: 'occ-1'),
      );
      expect(hit?.rayT, closeTo(5, 1e-9));
    });

    test('an edge hit (vertex filtered off) carries occurrenceId', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1'],
        partId: 'partB',
        worldTransform: translatedZ(5),
      );
      final hit = hitTestComponentInstanceEntities(
        ray: straightDownZ,
        viewportSize: viewportSize,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {'occ-1'},
        filter: const SelectionFilterState(vertex: false, edge: true, face: true, body: false),
      );
      expect(
        hit?.entity,
        const SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: 'b1', id: 5, occurrenceId: 'occ-1'),
      );
    });

    test('a plain face hit (vertex/edge off) carries occurrenceId', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1'],
        partId: 'partB',
        worldTransform: translatedZ(5),
      );
      final hit = hitTestComponentInstanceEntities(
        ray: straightDownZ,
        viewportSize: viewportSize,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {'occ-1'},
        filter: const SelectionFilterState(vertex: false, edge: false, face: true, body: false),
      );
      expect(
        hit?.entity,
        const SelectionEntityRef(kind: SelectionEntityKind.face, bodyId: 'b1', id: 7, occurrenceId: 'occ-1'),
      );
    });

    test('body filter on: a face hit resolves to the owning body, still carrying occurrenceId', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1'],
        partId: 'partB',
        worldTransform: translatedZ(5),
      );
      final hit = hitTestComponentInstanceEntities(
        ray: straightDownZ,
        viewportSize: viewportSize,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {'occ-1'},
        filter: const SelectionFilterState(vertex: false, edge: false, face: false, body: true),
      );
      expect(
        hit?.entity,
        const SelectionEntityRef(kind: SelectionEntityKind.body, bodyId: 'b1', occurrenceId: 'occ-1'),
      );
    });

    test(
      'the same Part definition placed twice resolves to two distinct occurrenceIds - the real Mate-authoring '
      'prerequisite this phase exists for',
      () {
        final first = AssemblyOccurrenceInstanceDto(
          occurrencePath: const ['occ-1'],
          partId: 'sharedPart',
          worldTransform: translatedZ(3),
        );
        final second = AssemblyOccurrenceInstanceDto(
          occurrencePath: const ['occ-2'],
          partId: 'sharedPart',
          worldTransform: translatedZ(8),
        );
        final geometry = [partGeometry('sharedPart')];
        // Face-only filter: an in-range topology vertex/edge would win the
        // priority tier outright regardless of rayT (as every other test
        // above already relies on), which would test vertex pixel-distance
        // math, not the rayT-based nearest-occurrence resolution this test
        // is actually about - see [nearBody]/[farBody]'s own doc comment
        // above for why a *fixed* world-space offset (this fixture's own
        // 0.01) reads as progressively *closer* in pixel terms the farther
        // away it sits, which would make the farther instance's vertex win
        // this exact scenario for the wrong reason entirely.
        const faceOnly = SelectionFilterState(vertex: false, edge: false, face: true, body: false);

        final nearHit = hitTestComponentInstanceEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          instances: [first, second],
          geometry: geometry,
          selectableOccurrencePaths: const {'occ-1', 'occ-2'},
          filter: faceOnly,
        );
        expect(nearHit?.entity.occurrenceId, 'occ-1');
        expect(nearHit?.entity.bodyId, 'b1');
        expect(nearHit?.entity.id, 7);

        // Excluding the nearer instance from selectability (as if only
        // occ-2 were within the currently-focused subtree) surfaces the
        // farther one instead, at the exact same local bodyId/id - proving
        // the two placements are only distinguishable by occurrenceId,
        // exactly the ambiguity 6a exists to resolve (`docs/assembly-
        // scope.md` §3: "the same Part placed twice ... must resolve to
        // two distinct mate targets, not one ambiguous one").
        final farHit = hitTestComponentInstanceEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          instances: [first, second],
          geometry: geometry,
          selectableOccurrencePaths: const {'occ-2'},
          filter: faceOnly,
        );
        expect(farHit?.entity.occurrenceId, 'occ-2');
        expect(farHit?.entity.bodyId, 'b1');
        expect(farHit?.entity.id, 7);
        expect(farHit?.entity, isNot(nearHit?.entity));
      },
    );

    test('an instance outside selectableOccurrencePaths is excluded entirely, not just deprioritized', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1'],
        partId: 'partB',
        worldTransform: translatedZ(5),
      );
      final hit = hitTestComponentInstanceEntities(
        ray: straightDownZ,
        viewportSize: viewportSize,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {},
      );
      expect(hit, isNull);
    });

    test('an empty occurrencePath (the root Part\'s own content) is always skipped', () {
      final rootInstance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const [],
        partId: 'root',
        worldTransform: translatedZ(0),
      );
      final hit = hitTestComponentInstanceEntities(
        ray: straightDownZ,
        viewportSize: viewportSize,
        instances: [rootInstance],
        geometry: [partGeometry('root')],
        selectableOccurrencePaths: const {''},
      );
      expect(hit, isNull);
    });

    test('a nested occurrencePath is joined with "/" in the hit\'s own occurrenceId', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1', 'occ-2'],
        partId: 'partB',
        worldTransform: translatedZ(5),
      );
      final hit = hitTestComponentInstanceEntities(
        ray: straightDownZ,
        viewportSize: viewportSize,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {'occ-1/occ-2'},
      );
      expect(hit?.entity.occurrenceId, 'occ-1/occ-2');
    });

    test('a ray missing every instance entirely returns null', () {
      final instance = AssemblyOccurrenceInstanceDto(
        occurrencePath: const ['occ-1'],
        partId: 'partB',
        worldTransform: translatedZ(-5), // behind the ray's origin - never intersects.
      );
      final hit = hitTestComponentInstanceEntities(
        ray: straightDownZ,
        viewportSize: viewportSize,
        instances: [instance],
        geometry: [partGeometry('partB')],
        selectableOccurrencePaths: const {'occ-1'},
      );
      expect(hit, isNull);
    });
  });

  group('bug report 2026-12-16: a concave edge of a placed component is not hidden by the faces it bounds', () {
    // hitTestBodies' V-groove (its group above), as a Part of its own placed by a transform: the edge (id 4) runs along Y at world
    // x=0.06, z=10 and its two faces rise towards the camera at the origin, so the ray meets face 0 at z~9.94, three times
    // kFaceOcclusionEpsilon in front of the edge, with the edge ~4.3 px off the cursor. [local] carries a world point into the Part's
    // own frame, the inverse of the placement; the instance's worldTransform puts it back.
    AssemblyBodyGeometryDto groove(String partId, List<double> Function(List<double> world) local,
        {List<List<int>> faceEdgeIds = const [[4], [4]]}) {
      List<List<double>> all(List<List<double>> world) => [for (final w in world) local(w)];
      final v = all(const [
        [0.06, -1, 10],
        [0.06, 1, 10],
        [-2, 1, 8],
        [-2, -1, 8],
        [2.06, 1, 8],
        [2.06, -1, 8],
      ]);
      final e = all(const [
        [0.06, -1, 10],
        [0.06, 1, 10],
      ]);
      return AssemblyBodyGeometryDto(partId: partId, bodies: [
        BodyMeshDto(
          bodyId: 'groove',
          source: 'computed',
          mesh: MeshDto(
            vertices: v,
            normals: const [],
            triangleIndices: const [
              [0, 1, 2],
              [0, 2, 3],
              [0, 4, 1],
              [0, 5, 4],
            ],
            faceIds: const [0, 0, 1, 1],
            faceEdgeIds: faceEdgeIds,
            topologyVertices: const [],
            topologyVertexIds: const [],
            edges: [...e[0], ...e[1]],
            edgeIds: const [4],
          ),
        ),
      ]);
    }

    // A sheet at world z=5 over the cursor, as its own Part.
    AssemblyBodyGeometryDto sheet(String partId, {List<List<int>> faceEdgeIds = const []}) => AssemblyBodyGeometryDto(partId: partId, bodies: [
          BodyMeshDto(
            bodyId: 'sheet',
            source: 'computed',
            mesh: MeshDto(
              vertices: const [
                [-1, -1, 5],
                [1, -1, 5],
                [0, 1, 5],
              ],
              normals: const [],
              triangleIndices: const [
                [0, 1, 2],
              ],
              faceIds: const [0],
              faceEdgeIds: faceEdgeIds,
              topologyVertices: const [],
              topologyVertexIds: const [],
              edges: const [],
              edgeIds: const [],
            ),
          ),
        ]);

    List<double> shifted(List<double> w) => [w[0] - 5, w[1], w[2] - 3]; // the placement below translates by (5, 0, 3)
    final shiftedBy = RigidTransformDto(translation: [5, 0, 3], rotationAxis: [0, 0, 0], rotationAngleDegrees: 0);
    // 90 degrees about Z takes a local (x, y, z) to the world (-y, x, z), so a world point is local (y, -x, z).
    List<double> turned(List<double> w) => [w[1], -w[0], w[2]];
    final turnedBy = RigidTransformDto(translation: [0, 0, 0], rotationAxis: [0, 0, 1], rotationAngleDegrees: 90);
    const edgeAndFace = SelectionFilterState(vertex: false, edge: true, face: true, body: false);

    HoverHit? pick(List<AssemblyOccurrenceInstanceDto> instances, List<AssemblyBodyGeometryDto> geometry,
        {Set<String>? selectable, double? orthographicHalfHeight}) =>
        hitTestComponentInstanceEntities(
          ray: straightDownZ,
          viewportSize: viewportSize,
          instances: instances,
          geometry: geometry,
          selectableOccurrencePaths: selectable ?? {for (final i in instances) i.occurrencePath.join('/')},
          filter: edgeAndFace,
          facesOccludeOtherHits: true,
          orthographicHalfHeight: orthographicHalfHeight,
        );

    test('the groove edge of a translated instance is picked, not the face in front of it', () {
      final hit = pick(
        [AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'g', worldTransform: shiftedBy)],
        [groove('g', shifted)],
      );
      expect(hit?.entity.kind, SelectionEntityKind.edge);
      expect(hit?.entity.id, 4);
      expect(hit?.entity.bodyId, 'groove');
      expect(hit?.entity.occurrenceId, 'occ-1');
    });

    test('the same in a rotated instance: the sight line is tested in the frame of the edge, not the Part\'s own', () {
      final hit = pick(
        [AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'g', worldTransform: turnedBy)],
        [groove('g', turned)],
      );
      expect(hit?.entity.kind, SelectionEntityKind.edge);
      expect(hit?.entity.occurrenceId, 'occ-1');
    });

    test('the same under an orthographic camera', () {
      final hit = pick(
        [AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'g', worldTransform: shiftedBy)],
        [groove('g', shifted)],
        orthographicHalfHeight: 50,
      );
      expect(hit?.entity.kind, SelectionEntityKind.edge);
      expect(hit?.entity.id, 4);
    });

    test('an edge the nearest face does not bound is still hidden by it (no regression)', () {
      final hit = pick(
        [AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'g', worldTransform: shiftedBy)],
        [groove('g', shifted, faceEdgeIds: const [[9], [9]])],
      );
      expect(hit?.entity.kind, SelectionEntityKind.face);
    });

    test('an edge that bounds the nearest face but is really out of sight stays hidden', () {
      // The sheet bounds edge 4 (as a cylinder's side face bounds the far half of its bottom circle) and sits over it: the edge's own
      // sight line meets the sheet first.
      final hit = pick(
        [AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'w', worldTransform: shiftedBy)],
        [
          AssemblyBodyGeometryDto(partId: 'w', bodies: [
            BodyMeshDto(
              bodyId: 'wrap',
              source: 'computed',
              mesh: MeshDto(
                vertices: const [
                  [-6, -1, 2],
                  [-4, -1, 2],
                  [-5, 1, 2],
                ],
                normals: const [],
                triangleIndices: const [
                  [0, 1, 2],
                ],
                faceIds: const [0],
                faceEdgeIds: const [
                  [4],
                ],
                topologyVertices: const [],
                topologyVertexIds: const [],
                edges: const [-4.94, -1, 7, -4.94, 1, 7],
                edgeIds: const [4],
              ),
            ),
          ]),
        ],
      );
      expect(hit?.entity.kind, SelectionEntityKind.face);
    });

    test('a face of another instance in front of the edge still hides it', () {
      // The groove edge is in view of its own faces, but a sheet of a second instance lies between it and the eye.
      final hit = pick(
        [
          AssemblyOccurrenceInstanceDto(occurrencePath: const ['groove'], partId: 'g', worldTransform: shiftedBy),
          AssemblyOccurrenceInstanceDto(
              occurrencePath: const ['sheet'], partId: 's', worldTransform: RigidTransformDto(translation: [0, 0, 0], rotationAxis: [0, 0, 0], rotationAngleDegrees: 0)),
        ],
        [groove('g', shifted), sheet('s')],
        selectable: const {'groove'},
      );
      expect(hit, isNull, reason: 'the sheet is not selectable and covers the groove: nothing behind it is offered');
    });
  });

}
