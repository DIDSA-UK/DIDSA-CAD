import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'gpu_ready.dart';
import 'package:didsa_cad_client/viewport3d/assembly_hover_link.dart';
import 'package:didsa_cad_client/viewport3d/mesh_geometry.dart' show boundsOfMesh;
import 'package:didsa_cad_client/viewport3d/part_viewport.dart';
import 'package:didsa_cad_client/viewport3d/sketch_geometry_3d.dart' show SketchGeometry3D;
import 'package:didsa_cad_client/viewport3d/render_mode.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';

/// A small box-like mesh carrying real face/edge/topology-vertex ids, so
/// hover/selection hit-testing in selection mode has something non-trivial
/// to resolve - mirrors the box reasoning already used in
/// `mesh_geometry_test.dart`'s bounds test (a 10x10x10
/// `BRepPrimAPI_MakeBox`), but kept to a single triangle/edge/vertex per id
/// since these tests only assert *that* a hit-test fires, not its exact
/// geometry.
final _boxMesh = MeshDto(
  vertices: [
    [0, 0, 0],
    [10, 0, 0],
    [0, 10, 0],
  ],
  normals: [
    [0, 0, 1],
    [0, 0, 1],
    [0, 0, 1],
  ],
  triangleIndices: [
    [0, 1, 2],
  ],
  faceIds: [1],
  edges: [0, 0, 0, 10, 0, 0],
  edgeIds: [1],
  topologyVertices: [
    [0, 0, 0],
  ],
  topologyVertexIds: [1],
);

/// Prompt A3: [PartViewport] now takes `bodies` (a list) rather than a
/// single `mesh` - one [BodyMeshDto] wrapping [_boxMesh] is the standard
/// fixture these tests pass wherever the old suite passed `mesh: _boxMesh`.
final _boxBody = BodyMeshDto(bodyId: 'body-1', source: 'computed', mesh: _boxMesh);

/// Returns whether [done] became true within [maxPumps] - callers that can
/// only proceed meaningfully once a real async gap (e.g. [PartViewport]'s
/// GPU/Impeller `Scene.initializeStaticResources()`) has actually resolved
/// the way they need use this to tell "resolved the way we needed" apart
/// from "gave up waiting", rather than barrelling ahead into an assertion
/// that can't distinguish a real regression from an environment that never
/// got there in the first place - see the "Fix 4... over empty space" test
/// below for the concrete case this exists for.
Future<bool> _pumpUntil(WidgetTester tester, bool Function() done, {int maxPumps = 100}) async {
  for (var i = 0; i < maxPumps; i++) {
    if (done()) return true;
    await tester.pump(const Duration(milliseconds: 100));
  }
  return done();
}

void main() {
  testWidgets(
    'Stage 23 Item 7: a drag gesture in Orbit mode triggers no selection/cursor logic',
    (tester) async {
      var selectionToggled = false;
      var selectionCleared = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: PartViewport(
                bodies: [_boxBody],
                selectedPlane: null,
                onPlaneTap: (_) {},
                onBackgroundTap: () {},
                // selectionMode defaults to false (Orbit mode) - left
                // unspecified here deliberately, so this test exercises the
                // real default rather than an explicitly-passed false.
                onSelectionToggle: (_) => selectionToggled = true,
                onClearSelection: () => selectionCleared = true,
              ),
            ),
          ),
        ),
      );
      await _pumpUntil(tester, () => gpuSpinnerGone());
      await tester.pump();

      // A drag is exactly the gesture the existing orbit handler reads -
      // Item 7 requires this to keep driving the camera, not the new
      // cursor/hover dispatch, and to never fire either selection callback.
      await tester.dragFrom(const Offset(200, 200), const Offset(40, 0));
      await tester.pump();

      expect(selectionToggled, isFalse);
      expect(selectionCleared, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Stage 23 Items 2/3: entering selection mode resets the cursor to the viewport centre',
    (tester) async {
      Widget buildViewport(bool selectionMode) {
        return MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: PartViewport(
                bodies: [_boxBody],
                selectedPlane: null,
                onPlaneTap: (_) {},
                onBackgroundTap: () {},
                selectionMode: selectionMode,
              ),
            ),
          ),
        );
      }

      await tester.pumpWidget(buildViewport(false));
      await _pumpUntil(tester, () => gpuSpinnerGone());
      await tester.pump();

      await tester.pumpWidget(buildViewport(true));
      await tester.pump();

      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Fix 4: tapping the viewport in selection mode over empty space (no mesh) clears the selection, not toggles an entity',
    (tester) async {
      var cleared = false;
      var toggled = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: PartViewport(
                bodies: const [],
                selectedPlane: null,
                onPlaneTap: (_) {},
                onBackgroundTap: () {},
                selectionMode: true,
                onSelectionToggle: (_) => toggled = true,
                onClearSelection: () => cleared = true,
              ),
            ),
          ),
        ),
      );
      // A plain "spinner gone" wait is ambiguous here: PartViewport's build()
      // also stops showing the spinner if Scene setup itself failed (no real
      // Impeller/GPU backend in this CI sandbox sets `_error`, per its
      // catchError handler), rendering a plain error Text with no Listener
      // wired up at all - a tap would then silently hit nothing rather than
      // ever reaching _onPointerDown/_onPointerEnd. Waiting for PartViewport's
      // *own* Listener (not a bare find.byType(Listener), which matches any
      // ambient Listener elsewhere in the tree - e.g. from Scaffold/
      // GestureDetector internals - and would return true immediately,
      // before Scene setup has actually finished) confirms the real
      // interactive tree is what's being tapped.
      final gpuReady = await _pumpUntil(
        tester,
        () => find.descendant(of: find.byType(PartViewport), matching: find.byType(Listener)).evaluate().isNotEmpty,
        maxPumps: 300,
      );
      // Bug fix: this used to barrel ahead into the tap/assert below
      // regardless, so a CI sandbox with no real Impeller/GPU backend (see
      // the comment above) read as a hard, misleading failure - identical
      // on the wire to a genuine tap-dispatch regression - rather than the
      // "can't exercise this here" it actually was. Same
      // capability-missing-skips-rather-than-fails shape already used
      // elsewhere in this suite for the host slvs FFI library (see
      // sketch_controller_test.dart's own markTestSkipped calls).
      if (!gpuReady) {
        markTestSkipped('PartViewport GPU/Impeller setup did not complete - no real GPU backend in this sandbox');
        return;
      }
      await tester.pump();

      // Fix 4: a tap (no drag) directly on the viewport commits the current
      // hover - here, nothing's under the cursor (no mesh), so it clears
      // the selection rather than toggling an entity.
      await tester.tap(find.byType(PartViewport));
      await tester.pump();

      expect(cleared, isTrue);
      expect(toggled, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Fix 4: a drag past the tap threshold in selection mode moves the cursor and commits no selection',
    (tester) async {
      var cleared = false;
      var toggled = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: PartViewport(
                bodies: [_boxBody],
                selectedPlane: null,
                onPlaneTap: (_) {},
                onBackgroundTap: () {},
                selectionMode: true,
                onSelectionToggle: (_) => toggled = true,
                onClearSelection: () => cleared = true,
              ),
            ),
          ),
        ),
      );
      await _pumpUntil(tester, () => gpuSpinnerGone());
      await tester.pump();

      // A drag well past the tap-travel threshold (10.0 logical pixels) must
      // move the cursor only - not commit a selection - per Fix 4's
      // tap-vs-drag disambiguation.
      await tester.dragFrom(const Offset(200, 200), const Offset(60, 0));
      await tester.pump();

      expect(cleared, isFalse);
      expect(toggled, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'on-device feedback: after the initial auto-frame, a later bodies update (e.g. a live '
    'feature-preview refresh) does not move the camera',
    (tester) async {
      final key = GlobalKey<PartViewportState>();
      Widget buildWith(BodyMeshDto body) => MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 400,
                child: PartViewport(
                  key: key,
                  bodies: [body],
                  selectedPlane: null,
                  onPlaneTap: (_) {},
                  onBackgroundTap: () {},
                ),
              ),
            ),
          );

      await tester.pumpWidget(buildWith(_boxBody));
      await _pumpUntil(tester, () => gpuSpinnerGone());
      await tester.pump();

      final targetAfterFirstFrame = key.currentState!.debugCameraTarget.clone();

      // A different body, shifted well away from the first - simulating a
      // live preview refresh (e.g. Revolve's axis picker debouncing a new
      // preview mesh) landing new geometry at a different location.
      final shiftedBody = BodyMeshDto(
        bodyId: 'body-1',
        source: 'computed',
        mesh: MeshDto(
          vertices: [
            [100, 100, 100],
            [110, 100, 100],
            [100, 110, 100],
          ],
          normals: _boxMesh.normals,
          triangleIndices: _boxMesh.triangleIndices,
        ),
      );
      await tester.pumpWidget(buildWith(shiftedBody));
      await tester.pump();

      final targetAfterSecondUpdate = key.currentState!.debugCameraTarget;
      expect(targetAfterSecondUpdate.x, targetAfterFirstFrame.x);
      expect(targetAfterSecondUpdate.y, targetAfterFirstFrame.y);
      expect(targetAfterSecondUpdate.z, targetAfterFirstFrame.z);
    },
  );

  testWidgets('a 3D sketch beside the body is part of what Fit shows, and does not move the view after an edit that moved nothing', (tester) async {
    final key = GlobalKey<PartViewportState>();
    await tester.pumpWidget(
      MaterialApp(
        home: PartViewport(
          key: key,
          bodies: [BodyMeshDto(bodyId: 'body-1', source: 'computed', mesh: _boxMesh)],
          sketchGeometries: {
            's': SketchGeometry3D(
              lineSegments: [(vm.Vector3.zero(), vm.Vector3(2000, 0, 0))],
              lineIds: const ['l'],
              // The origin is not one of its points.
              points: [vm.Vector3(2000, 0, 0)],
              pointIds: const ['b'],
              circlePolygons: const [],
              circleIds: const [],
            ),
          },
          framedSketchIds: const {'s'},
          selectedPlane: null,
          onPlaneTap: (_) {},
          onBackgroundTap: () {},
        ),
      ),
    );
    await tester.pump();
    final framed = key.currentState!.debugFramingBounds!;
    for (final end in [vm.Vector3.zero(), vm.Vector3(2000, 0, 0), vm.Vector3(5, 5, 0)]) {
      expect(framed.center.distanceTo(end), lessThanOrEqualTo(framed.boundingSphereRadius + 1e-3));
    }
    key.currentState!.debugMarkFramedAt(boundsOfMesh(_boxMesh)!.center);
    final was = key.currentState!.debugCameraTarget.clone();
    key.currentState!.reframeCameraIfStillFollowing();
    expect(key.currentState!.debugCameraTarget.distanceTo(was), lessThan(1e-6));
  });

  testWidgets(
    'bug fix (bug report: "when orbiting a part, it sometimes orbits about the wrong point"): '
    'reframeCameraIfStillFollowing re-centers the camera once explicitly called after geometry '
    'moves well away from where it was first framed - unlike an ordinary widget.bodies update '
    '(the previous test), which must never move the camera on its own',
    (tester) async {
      final key = GlobalKey<PartViewportState>();
      final shiftedBody = BodyMeshDto(
        bodyId: 'body-1',
        source: 'computed',
        mesh: MeshDto(
          vertices: [
            [100, 100, 100],
            [110, 100, 100],
            [100, 110, 100],
          ],
          normals: _boxMesh.normals,
          triangleIndices: _boxMesh.triangleIndices,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: PartViewport(
                key: key,
                bodies: [shiftedBody],
                selectedPlane: null,
                onPlaneTap: (_) {},
                onBackgroundTap: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Simulates the real one-time auto-frame having already happened at
      // the *original* body's own centre - see [debugMarkFramedAt]'s own
      // doc comment for why this stands in for the real trigger (needs a
      // real GPU/Impeller backend this widget-test harness doesn't have).
      key.currentState!.debugMarkFramedAt(vm.Vector3(5, 5, 0));

      // Now the explicit call [PartScreen] makes after a committed change -
      // this must actually move the target onto the current geometry's
      // centre, since the camera hasn't been panned away from where it was
      // auto-framed.
      key.currentState!.reframeCameraIfStillFollowing();
      await tester.pump();

      // [shiftedBody]'s own AABB centre - min (100,100,100), max
      // (110,110,100) - matches [MeshBounds]'s "bounding centre, not vertex
      // average" contract (see that class's own doc comment).
      final targetAfterReframe = key.currentState!.debugCameraTarget;
      expect(targetAfterReframe.x, closeTo(105.0, 1e-6));
      expect(targetAfterReframe.y, closeTo(105.0, 1e-6));
      expect(targetAfterReframe.z, closeTo(100.0, 1e-6));
    },
  );

  testWidgets(
    'reframeCameraIfStillFollowing never fights a deliberate user pan, even when the geometry '
    'centre has since moved',
    (tester) async {
      final key = GlobalKey<PartViewportState>();
      final shiftedBody = BodyMeshDto(
        bodyId: 'body-1',
        source: 'computed',
        mesh: MeshDto(
          vertices: [
            [100, 100, 100],
            [110, 100, 100],
            [100, 110, 100],
          ],
          normals: _boxMesh.normals,
          triangleIndices: _boxMesh.triangleIndices,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: PartViewport(
                key: key,
                bodies: [shiftedBody],
                selectedPlane: null,
                onPlaneTap: (_) {},
                onBackgroundTap: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      key.currentState!.debugMarkFramedAt(vm.Vector3(5, 5, 0));

      // User pans the camera away from the auto-framed target on purpose.
      key.currentState!.debugPanCameraTarget(vm.Vector3(500, 500, 500));
      final targetAfterUserPan = key.currentState!.debugCameraTarget.clone();

      key.currentState!.reframeCameraIfStillFollowing();
      await tester.pump();

      final targetAfterReframe = key.currentState!.debugCameraTarget;
      expect(targetAfterReframe.x, targetAfterUserPan.x);
      expect(targetAfterReframe.y, targetAfterUserPan.y);
      expect(targetAfterReframe.z, targetAfterUserPan.z);
    },
  );

  // --- LOD (docs/lod-strategy/01-design.md SS5 chunk 5): coarseOverlayMeshes
  // / transientCoarsePreviewBodies -------------------------------------------

  testWidgets(
    'coarseOverlayMeshes renders a Node for the real body id - never a separate/extra one',
    (tester) async {
      final key = GlobalKey<PartViewportState>();
      final coarseMesh = MeshDto(
        vertices: [
          [0, 0, 0],
          [5, 0, 0],
          [0, 5, 0],
        ],
        normals: _boxMesh.normals,
        triangleIndices: _boxMesh.triangleIndices,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: PartViewport(
                key: key,
                bodies: [_boxBody],
                selectedPlane: null,
                onPlaneTap: (_) {},
                onBackgroundTap: () {},
                coarseOverlayMeshes: {'body-1': coarseMesh},
              ),
            ),
          ),
        ),
      );
      final gpuReady = await _pumpUntil(
        tester,
        () => gpuSpinnerGone(),
        maxPumps: 300,
      );
      if (!gpuReady) {
        markTestSkipped('PartViewport GPU/Impeller setup did not complete - no real GPU backend in this sandbox');
        return;
      }
      await tester.pump();

      // Substitutes the real Body's own rendered mesh - `bodies` (and so
      // hit-testing/selection) is keyed by `body-1` either way, so the
      // coarse override must never mint any extra id of its own.
      expect(key.currentState!.debugMeshNodeBodyIds, {'body-1'});
      expect(key.currentState!.debugTransientMeshNodeBodyIds, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'transientCoarsePreviewBodies renders into its own node set, separate from the real bodies',
    (tester) async {
      final key = GlobalKey<PartViewportState>();
      final previewMesh = MeshDto(
        vertices: [
          [20, 20, 20],
          [25, 20, 20],
          [20, 25, 20],
        ],
        normals: _boxMesh.normals,
        triangleIndices: _boxMesh.triangleIndices,
      );
      final previewBody = BodyMeshDto(bodyId: 'coarse-preview', source: 'coarse', mesh: previewMesh);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: PartViewport(
                key: key,
                bodies: [_boxBody],
                selectedPlane: null,
                onPlaneTap: (_) {},
                onBackgroundTap: () {},
                transientCoarsePreviewBodies: [previewBody],
              ),
            ),
          ),
        ),
      );
      final gpuReady = await _pumpUntil(
        tester,
        () => gpuSpinnerGone(),
        maxPumps: 300,
      );
      if (!gpuReady) {
        markTestSkipped('PartViewport GPU/Impeller setup did not complete - no real GPU backend in this sandbox');
        return;
      }
      await tester.pump();

      expect(key.currentState!.debugMeshNodeBodyIds, {'body-1'});
      expect(key.currentState!.debugTransientMeshNodeBodyIds, {'coarse-preview'});
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'clearing transientCoarsePreviewBodies (the real create call returning) removes its Node',
    (tester) async {
      final key = GlobalKey<PartViewportState>();
      final previewBody = BodyMeshDto(
        bodyId: 'coarse-preview',
        source: 'coarse',
        mesh: MeshDto(
          vertices: [
            [20, 20, 20],
            [25, 20, 20],
            [20, 25, 20],
          ],
          normals: _boxMesh.normals,
          triangleIndices: _boxMesh.triangleIndices,
        ),
      );
      Widget buildWith(List<BodyMeshDto> transientBodies) => MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 400,
                child: PartViewport(
                  key: key,
                  bodies: [_boxBody],
                  selectedPlane: null,
                  onPlaneTap: (_) {},
                  onBackgroundTap: () {},
                  transientCoarsePreviewBodies: transientBodies,
                ),
              ),
            ),
          );

      await tester.pumpWidget(buildWith([previewBody]));
      final gpuReady = await _pumpUntil(
        tester,
        () => gpuSpinnerGone(),
        maxPumps: 300,
      );
      if (!gpuReady) {
        markTestSkipped('PartViewport GPU/Impeller setup did not complete - no real GPU backend in this sandbox');
        return;
      }
      await tester.pump();
      expect(key.currentState!.debugTransientMeshNodeBodyIds, {'coarse-preview'});

      await tester.pumpWidget(buildWith(const []));
      await tester.pump();

      expect(key.currentState!.debugTransientMeshNodeBodyIds, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  group('assembly lens instances', () {
    RigidTransformDto at(double x) =>
        RigidTransformDto(translation: [x, 0, 0], rotationAxis: const [0, 0, 1], rotationAngleDegrees: 0);

    final childGeometry = AssemblyBodyGeometryDto(
      partId: 'child',
      bodies: [BodyMeshDto(bodyId: 'child-body', source: 'computed', mesh: _boxMesh)],
    );
    // What the backend used to return for a geometry-less root.
    final rootPlaceholderGeometry = AssemblyBodyGeometryDto(
      partId: 'root',
      bodies: [BodyMeshDto(bodyId: 'placeholder', source: 'placeholder', mesh: _boxMesh)],
    );

    /// Returns whether the GPU scene came up; tests skip themselves when it
    /// did not (no real GPU backend in a headless sandbox), like the other
    /// node-graph tests above.
    Future<bool> pumpViewport(
      WidgetTester tester,
      GlobalKey<PartViewportState> key, {
      ViewportRenderMode renderMode = ViewportRenderMode.shaded,
      List<AssemblyOccurrenceInstanceDto>? instances,
      List<AssemblyBodyGeometryDto>? geometry,
      List<String> focusedPath = const [],
      Set<SelectionEntityRef> selected = const {},
      bool contextOnly = false,
      bool skipWithoutGpu = true,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 400,
              child: PartViewport(
                key: key,
                assemblyContextOnly: contextOnly,
                bodies: const [],
                selectedPlane: null,
                onPlaneTap: (_) {},
                onBackgroundTap: () {},
                renderMode: renderMode,
                assemblyGeometry: geometry ?? [childGeometry],
                assemblyInstances: instances ??
                    [AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'child', worldTransform: at(0))],
                focusedOccurrencePath: focusedPath,
                selectedEntities: selected,
              ),
            ),
          ),
        ),
      );
      final gpuReady = await _pumpUntil(
        tester,
        () => gpuSpinnerGone(),
        maxPumps: 300,
      );
      await tester.pump();
      if (!gpuReady && skipWithoutGpu) markTestSkipped('PartViewport GPU/Impeller setup did not complete - no real GPU backend in this sandbox');
      return gpuReady;
    }

    // X8 (F2): the sketcher's context. Selectability does not need the GPU, so this runs everywhere.
    testWidgets('assemblyContextOnly: nothing can be picked or hovered, with or without a focus', (tester) async {
      final key = GlobalKey<PartViewportState>();
      final instances = [
        AssemblyOccurrenceInstanceDto(occurrencePath: const [], partId: 'root', worldTransform: at(0)),
        AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-2'], partId: 'child', worldTransform: at(20)),
        AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1', 'inner'], partId: 'child', worldTransform: at(30)),
      ];
      await pumpViewport(tester, key, instances: instances, focusedPath: const ['occ-1'], skipWithoutGpu: false);
      expect(key.currentState!.debugSelectableOccurrencePaths, {'occ-1/inner'},
          reason: 'without the flag, what is nested in the focus stays pickable (the part screen)');

      await pumpViewport(tester, key, instances: instances, focusedPath: const ['occ-1'], contextOnly: true, skipWithoutGpu: false);
      expect(key.currentState!.debugSelectableOccurrencePaths, isEmpty);
      expect(tester.takeException(), isNull);
    });

    // Review (X8): the context must not aim the camera, but the zoom range and the clip still count it. No GPU needed.
    testWidgets('assemblyContextOnly: the context is left out of the framing but not of the zoom range', (tester) async {
      final far = [AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-2'], partId: 'child', worldTransform: at(5000))];
      final plain = GlobalKey<PartViewportState>();
      await pumpViewport(tester, plain, instances: far, skipWithoutGpu: false);
      expect(plain.currentState!.debugAssemblyInstanceBounds(forFraming: true), isNotNull);
      final context = GlobalKey<PartViewportState>();
      await pumpViewport(tester, context, instances: far, contextOnly: true, skipWithoutGpu: false);
      expect(context.currentState!.debugAssemblyInstanceBounds(forFraming: true), isNull);
      expect(context.currentState!.debugAssemblyInstanceBounds(), isNotNull);
      expect(context.currentState!.debugAssemblyInstanceBounds()!.center.x, closeTo(5000, 100));
      expect(tester.takeException(), isNull);
    });

    // GPU-backed (skipped without one): the context is drawn.
    testWidgets('assemblyContextOnly: the instances are drawn, the focused one is left to the bodies', (tester) async {
      final key = GlobalKey<PartViewportState>();
      if (!await pumpViewport(
        tester,
        key,
        contextOnly: true,
        focusedPath: const ['occ-1'],
        instances: [
          AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'child', worldTransform: at(0)),
          AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-2'], partId: 'child', worldTransform: at(20)),
        ],
      )) {
        return;
      }
      expect(key.currentState!.debugAssemblyInstanceNodeKeys, {'occ-2/child-body'});
      expect(tester.takeException(), isNull);
    });

    testWidgets('wireframe: occurrence bodies get edges but no filled faces; shaded restores faces', (tester) async {
      final key = GlobalKey<PartViewportState>();
      if (!await pumpViewport(tester, key, renderMode: ViewportRenderMode.shaded)) return;
      expect(key.currentState!.debugAssemblyInstanceNodeKeys, {'occ-1/child-body'});
      expect(key.currentState!.debugAssemblyInstanceEdgesNodeKeys, isEmpty);

      await pumpViewport(tester, key, renderMode: ViewportRenderMode.wireframe);
      expect(key.currentState!.debugAssemblyInstanceNodeKeys, isEmpty);
      expect(key.currentState!.debugAssemblyInstanceEdgesNodeKeys, {'occ-1/child-body'});

      await pumpViewport(tester, key, renderMode: ViewportRenderMode.shaded);
      expect(key.currentState!.debugAssemblyInstanceNodeKeys, {'occ-1/child-body'});
      expect(key.currentState!.debugAssemblyInstanceEdgesNodeKeys, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a placeholder body is never rendered, even for the root instance shown while focused', (
      tester,
    ) async {
      final key = GlobalKey<PartViewportState>();
      if (!await pumpViewport(
        tester,
        key,
        renderMode: ViewportRenderMode.shadedWithEdges,
        focusedPath: const ['occ-1'],
        geometry: [rootPlaceholderGeometry, childGeometry],
        instances: [
          AssemblyOccurrenceInstanceDto(occurrencePath: const [], partId: 'root', worldTransform: at(0)),
          AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'child', worldTransform: at(0)),
          AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-2'], partId: 'child', worldTransform: at(20)),
        ],
      )) {
        return;
      }

      expect(key.currentState!.debugAssemblyInstanceNodeKeys, {'occ-2/child-body'});
      expect(key.currentState!.debugAssemblyInstanceEdgesNodeKeys, {'occ-2/child-body'});
      expect(tester.takeException(), isNull);
    });

    // C4 (#12): the tree row under the pointer lights its part. GPU-backed like the node-graph tests around it (skipped without one).
    testWidgets('the tree hover lights a shown component and nothing for a hidden one', (tester) async {
      final key = GlobalKey<PartViewportState>();
      final hover = ValueNotifier<ViewportTreeHover?>(null);
      Future<bool> pump({required bool hidden}) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 400,
                child: PartViewport(
                  key: key,
                  bodies: const [],
                  selectedPlane: null,
                  onPlaneTap: (_) {},
                  onBackgroundTap: () {},
                  renderMode: ViewportRenderMode.shaded,
                  assemblyGeometry: [childGeometry],
                  assemblyInstances: [
                    AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'child', worldTransform: at(0), hidden: hidden),
                  ],
                  treeHover: hover,
                ),
              ),
            ),
          ),
        );
        final ready = await _pumpUntil(tester, () => gpuSpinnerGone(), maxPumps: 300);
        await tester.pump();
        return ready;
      }

      if (!await pump(hidden: false)) {
        markTestSkipped('PartViewport GPU/Impeller setup did not complete - no real GPU backend in this sandbox');
        return;
      }
      hover.value = const ViewportTreeHover(instanceKeys: {'occ-1'});
      await tester.pump();
      expect(key.currentState!.debugTreeHoverNodeCount, 1);
      hover.value = null;
      await tester.pump();
      expect(key.currentState!.debugTreeHoverNodeCount, 0, reason: 'cleared');

      await pump(hidden: true);
      hover.value = const ViewportTreeHover(instanceKeys: {'occ-1'});
      await tester.pump();
      expect(key.currentState!.debugTreeHoverNodeCount, 0, reason: 'hidden: not drawn, so not lit');
      expect(tester.takeException(), isNull);
    });

    // X4 (F4): the pointer hover is not drawn on an entity that is already selected (two coplanar overlays flickered). GPU-backed (skipped without one).
    testWidgets('F4: no hover overlay on a selected face; one on an unselected face; the overlay comes back when the face is deselected', (tester) async {
      final key = GlobalKey<PartViewportState>();
      const face = SelectionEntityRef(kind: SelectionEntityKind.face, bodyId: 'body-1', id: 1);
      Future<bool> pump(Set<SelectionEntityRef> selected) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 400,
                child: PartViewport(
                  key: key,
                  bodies: [_boxBody],
                  selectedPlane: null,
                  onPlaneTap: (_) {},
                  onBackgroundTap: () {},
                  selectionMode: true,
                  selectedEntities: selected,
                ),
              ),
            ),
          ),
        );
        final ready = await _pumpUntil(tester, () => gpuSpinnerGone(), maxPumps: 300);
        await tester.pump();
        return ready;
      }

      if (!await pump({face})) {
        markTestSkipped('PartViewport GPU/Impeller setup did not complete - no real GPU backend in this sandbox');
        return;
      }
      key.currentState!.debugSetHoverHit(const HoverHit(entity: face, rayT: 1));
      await tester.pump();
      expect(key.currentState!.debugHoverNode, isNull, reason: 'the selected face carries the selected look alone');
      await pump(const {});
      key.currentState!.debugSetHoverHit(const HoverHit(entity: face, rayT: 1));
      await tester.pump();
      expect(key.currentState!.debugHoverNode, isNotNull, reason: 'an unselected face is lit by the hover');
      await pump({face});
      expect(key.currentState!.debugHoverNode, isNull, reason: 'selecting the hovered face takes the hover overlay off it');
      expect(tester.takeException(), isNull);
    });

    testWidgets('C4-4: a tree hover set before the scene exists lights once the scene is made', (tester) async {
      final key = GlobalKey<PartViewportState>();
      final hover = ValueNotifier<ViewportTreeHover?>(const ViewportTreeHover(instanceKeys: {'occ-1'}));
      Future<bool> pump({required bool hidden}) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 400,
                child: PartViewport(
                  key: key,
                  bodies: const [],
                  selectedPlane: null,
                  onPlaneTap: (_) {},
                  onBackgroundTap: () {},
                  renderMode: ViewportRenderMode.shaded,
                  assemblyGeometry: [childGeometry],
                  assemblyInstances: [
                    AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'child', worldTransform: at(0), hidden: hidden),
                  ],
                  treeHover: hover,
                ),
              ),
            ),
          ),
        );
        final ready = await _pumpUntil(tester, () => gpuSpinnerGone(), maxPumps: 300);
        await tester.pump();
        return ready;
      }

      if (!await pump(hidden: false)) {
        markTestSkipped('PartViewport GPU/Impeller setup did not complete - no real GPU backend in this sandbox');
        return;
      }
      // The hover was there before the scene: no new value came, the scene's creation applied it.
      expect(key.currentState!.debugTreeHoverNodeCount, 1);
      expect(tester.takeException(), isNull);
    });

    // The user's report: a part hidden while selected kept its solid selected faces, so it looked as if it were still there.
    testWidgets('a selected component that is hidden is drawn see-through, not solid, and solid again when shown', (tester) async {
      final key = GlobalKey<PartViewportState>();
      const component = SelectionEntityRef(kind: SelectionEntityKind.component, occurrenceId: 'occ-1');
      List<AssemblyOccurrenceInstanceDto> placed({required bool hidden, double x = 0}) =>
          [AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'child', worldTransform: at(x), hidden: hidden)];

      if (!await pumpViewport(tester, key, selected: {component}, instances: placed(hidden: false))) return;
      PartViewportState state() => key.currentState!;
      expect(state().debugSelectedFacesNode, isNotNull);
      expect(state().debugHiddenSelectionNodes, isEmpty);

      await pumpViewport(tester, key, selected: {component}, instances: placed(hidden: true));
      expect(state().debugSelectedFacesNode, isNull, reason: 'no solid faces left behind');
      final ghosts = state().debugHiddenSelectionNodes;
      expect(ghosts, isNotEmpty);

      await pumpViewport(tester, key, selected: {component}, instances: placed(hidden: true, x: 25));
      expect(state().debugHiddenSelectionNodes, isNotEmpty);
      expect(identical(state().debugHiddenSelectionNodes.first, ghosts.first), isFalse, reason: 'it follows the component');

      // Hidden and not selected: nothing. Selected again (its tree row): see-through at once.
      await pumpViewport(tester, key, instances: placed(hidden: true));
      expect(state().debugHiddenSelectionNodes, isEmpty);
      await pumpViewport(tester, key, selected: {component}, instances: placed(hidden: true));
      expect(state().debugHiddenSelectionNodes, isNotEmpty);
      expect(state().debugSelectedFacesNode, isNull);

      await pumpViewport(tester, key, selected: {component}, instances: placed(hidden: false));
      expect(state().debugSelectedFacesNode, isNotNull);
      expect(state().debugHiddenSelectionNodes, isEmpty);
      expect(tester.takeException(), isNull);
    });

    group('selected component highlight follows the component', () {
      final selection = {const SelectionEntityRef(kind: SelectionEntityKind.component, occurrenceId: 'occ-1')};

      testWidgets('is rebuilt when the selected instance moves, and left alone when an unrelated one does', (
        tester,
      ) async {
        final key = GlobalKey<PartViewportState>();
        AssemblyOccurrenceInstanceDto instance(String id, double x) =>
            AssemblyOccurrenceInstanceDto(occurrencePath: [id], partId: 'child', worldTransform: at(x));

        if (!await pumpViewport(tester, key, selected: selection, instances: [instance('occ-1', 0), instance('occ-2', 30)])) return;
        final initial = key.currentState!.debugSelectedFacesNode;
        expect(initial, isNotNull);

        // An unrelated instance moving must not rebuild the highlight.
        await pumpViewport(tester, key, selected: selection, instances: [instance('occ-1', 0), instance('occ-2', 50)]);
        expect(identical(key.currentState!.debugSelectedFacesNode, initial), isTrue);

        // The selected instance moving must.
        await pumpViewport(tester, key, selected: selection, instances: [instance('occ-1', 25), instance('occ-2', 50)]);
        final moved = key.currentState!.debugSelectedFacesNode;
        expect(moved, isNotNull);
        expect(identical(moved, initial), isFalse);
        expect(tester.takeException(), isNull);
      });

      testWidgets('is hidden during a gizmo drag and rebuilt at the final pose when it ends', (tester) async {
        final key = GlobalKey<PartViewportState>();
        AssemblyOccurrenceInstanceDto instance(double x) =>
            AssemblyOccurrenceInstanceDto(occurrencePath: const ['occ-1'], partId: 'child', worldTransform: at(x));

        if (!await pumpViewport(tester, key, selected: selection, instances: [instance(0)])) return;
        final initial = key.currentState!.debugSelectedFacesNode;
        expect(initial, isNotNull);

        key.currentState!.debugForceComponentGizmoDrag(1);
        await tester.pump();
        expect(key.currentState!.debugSelectedFacesNode, isNull);

        // Live drag updates keep the highlight hidden rather than rebuilding it.
        await pumpViewport(tester, key, selected: selection, instances: [instance(10)]);
        await pumpViewport(tester, key, selected: selection, instances: [instance(20)]);
        expect(key.currentState!.debugSelectedFacesNode, isNull);

        key.currentState!.debugEndComponentGizmoDrag();
        await tester.pump();
        final rebuilt = key.currentState!.debugSelectedFacesNode;
        expect(rebuilt, isNotNull);
        expect(identical(rebuilt, initial), isFalse);
        expect(tester.takeException(), isNull);
      });
    });
  });
}
