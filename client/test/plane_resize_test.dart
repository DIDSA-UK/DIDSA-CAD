import 'dart:math' as math;

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/viewport3d/create_plane_geometry_3d.dart';
import 'package:didsa_cad_client/viewport3d/mesh_geometry.dart' show localRayFromWorldRay;
import 'package:didsa_cad_client/viewport3d/orbit_camera.dart';
import 'package:didsa_cad_client/viewport3d/part_viewport.dart';
import 'package:didsa_cad_client/viewport3d/plane_resize.dart';
import 'package:didsa_cad_client/viewport3d/reference_planes.dart' show kAllReferencePlanes;
import 'package:didsa_cad_client/viewport3d/screen_projection.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_scene/scene.dart' show Camera;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

/// The handles that size a made plane (`plane_resize.dart`), and their drag in the viewport.

const _size = Size(400, 400);

ResolvedPlaneGeometry _flat([PlaneExtent extent = const PlaneExtent(-5, -10, 25, 10), double z = 0]) => ResolvedPlaneGeometry(
      origin: vm.Vector3(0, 0, z),
      normal: vm.Vector3(0, 0, 1),
      xAxis: vm.Vector3(1, 0, 0),
      yAxis: vm.Vector3(0, 1, 0),
      extent: extent,
    );

/// Looking down on XY, tipped by [tip] radians, 80 mm away.
OrbitCamera _above({double tip = 0, bool perspective = true}) => OrbitCamera()
  ..isPerspective = perspective
  ..orientation = vm.Quaternion.axisAngle(vm.Vector3(1, 0, 0), tip)
  ..distance = 80;

void main() {
  final focus = vm.Matrix4.translationValues(7, -3, 12) * vm.Matrix4.rotationY(0.4) * vm.Matrix4.rotationZ(0.7) as vm.Matrix4;

  for (final perspective in [true, false]) {
    for (final placed in [null, focus]) {
      group('${perspective ? 'perspective' : 'orthographic'}, ${placed == null ? 'the open part' : 'a part in an assembly'}', () {
        late Camera camera;
        setUp(() => camera = _above(tip: 0.5, perspective: perspective).cameraFor(_size));
        final plane = _flat();

        vm.Ray rayAt(Offset at) {
          final ray = camera.screenPointToRay(at, _size);
          return placed == null ? ray : localRayFromWorldRay(placed, ray);
        }

        Offset screen(double x, double y) => worldToScreenFocused(camera, _size, placed, plane.pointAt(x, y))!;

        PlaneResizeDrag begin(PlaneHandle handle, Offset at) => PlaneResizeDrag.begin('p', handle, plane,
            ray: rayAt(at), camera: camera, viewSize: _size, focus: placed)!;

        test('the corners are where the plane is drawn', () {
          final places = planeHandlePlaces(camera, _size, plane, focus: placed);
          expect(places[PlaneHandle.minMin], screen(-5, -10));
          expect(places[PlaneHandle.maxMin], screen(25, -10));
          expect(places[PlaneHandle.maxMax], screen(25, 10));
          expect(places[PlaneHandle.minMax], screen(-5, 10));
        });

        test('a corner follows the pointer from where it was taken, and the opposite corner stays', () {
          final corner = screen(25, 10);
          final taken = corner + const Offset(6, -4); // not in the middle of the dot
          final drag = begin(PlaneHandle.maxMax, taken);
          expect(drag.extentAt(rayAt(taken)), plane.extent, reason: 'it does not jump');
          final to = screen(33, 14);
          final extent = drag.extentAt(rayAt(to))!;
          // Taken off its middle: the difference is that of the two places in the plane.
          final direct = begin(PlaneHandle.maxMax, corner).extentAt(rayAt(to))!;
          expect(direct.maxX, closeTo(33, 0.01));
          expect(direct.maxY, closeTo(14, 0.01));
          expect(extent.maxX, isNot(closeTo(33, 0.1)));
          for (final e in [extent, direct]) {
            expect((e.minX, e.minY), (-5, -10));
          }
        });

        test('each handle moves its own sides', () {
          for (final (handle, moved) in [
            (PlaneHandle.minMin, {'minX', 'minY'}),
            (PlaneHandle.maxMin, {'maxX', 'minY'}),
            (PlaneHandle.maxMax, {'maxX', 'maxY'}),
            (PlaneHandle.minMax, {'minX', 'maxY'}),
            (PlaneHandle.minX, {'minX'}),
            (PlaneHandle.maxX, {'maxX'}),
            (PlaneHandle.minY, {'minY'}),
            (PlaneHandle.maxY, {'maxY'}),
          ]) {
            final (x, y) = handle.on(plane.extent);
            final extent = begin(handle, screen(x, y)).extentAt(rayAt(screen(x + 1, y + 2)))!;
            final from = plane.extent;
            expect({
              if (extent.minX != from.minX) 'minX',
              if (extent.maxX != from.maxX) 'maxX',
              if (extent.minY != from.minY) 'minY',
              if (extent.maxY != from.maxY) 'maxY',
            }, moved, reason: '$handle');
          }
        });

        test('it does not turn inside out', () {
          final extent = begin(PlaneHandle.maxMax, screen(25, 10)).extentAt(rayAt(screen(-20, -25)))!;
          expect((extent.minX, extent.minY), (-5, -10));
          expect(extent.width, greaterThan(0));
          // 24 px along each side, where the handle was.
          final perMm = (screen(25, 10) - screen(24.9, 10)).distance / 0.1;
          expect(extent.width * perMm, closeTo(kPlaneMinSidePx, 0.5));
        });
      });
    }
  }

  test('a plane larger than the view: the handles behind the camera are left out', () {
    final camera = _above(tip: 1.2).cameraFor(_size);
    final places = planeHandlePlaces(camera, _size, _flat(const PlaneExtent(-1000, -1000, 1000, 1000)));
    expect(places.length, inExclusiveRange(1, 8));
  });

  test('the middle of a side has a handle only where the side is long enough on the screen', () {
    final camera = _above();
    final perPixel = camera.worldPerPixelAt(vm.Vector3.zero(), _size.height)!;
    Set<PlaneHandle> sides(double widthPx, double heightPx) => planeHandlePlaces(
          camera.cameraFor(_size),
          _size,
          _flat(PlaneExtent(0, 0, widthPx * perPixel, heightPx * perPixel)),
        ).keys.where((h) => !h.isCorner).toSet();
    expect(sides(118, 118), isEmpty);
    expect(sides(122, 118), {PlaneHandle.minY, PlaneHandle.maxY});
    expect(sides(118, 122), {PlaneHandle.minX, PlaneHandle.maxX});
    expect(sides(122, 122), hasLength(4));
  });

  test('a plane seen nearly edge on has none', () {
    for (final perspective in [true, false]) {
      Map<PlaneHandle, Offset> at(double degreesOff) => planeHandlePlaces(
          _above(tip: math.pi / 2 - degreesOff * math.pi / 180, perspective: perspective).cameraFor(_size), _size, _flat(const PlaneExtent.square(20)));
      expect(at(4), isEmpty);
      expect(at(7), isNotEmpty);
    }
  });

  test('a press takes the nearest handle in reach, a corner before a side', () {
    const places = {PlaneHandle.minMin: Offset(100, 100), PlaneHandle.maxMin: Offset(130, 100), PlaneHandle.minY: Offset(115, 100)};
    expect(hitTestPlaneHandles(places, const Offset(114, 100), touch: true), PlaneHandle.minMin);
    expect(hitTestPlaneHandles(places, const Offset(116, 100), touch: true), PlaneHandle.maxMin);
    expect(hitTestPlaneHandles(places, const Offset(114, 100), touch: false), PlaneHandle.minY);
    expect(hitTestPlaneHandles(places, const Offset(100, 121), touch: true), PlaneHandle.minMin);
    expect(hitTestPlaneHandles(places, const Offset(100, 123), touch: true), isNull);
    expect(hitTestPlaneHandles(places, const Offset(100, 109), touch: false), PlaneHandle.minMin);
    expect(hitTestPlaneHandles(places, const Offset(100, 111), touch: false), isNull);
  });

  test('a side shorter than the least stays as it is, and none goes under 0.1 mm', () {
    final far = _above();
    final small = _flat(const PlaneExtent(0, 0, 0.5, 40));
    Offset screen(Camera c, double x, double y) => worldToScreen(c, _size, small.pointAt(x, y))!;
    final camera = far.cameraFor(_size);
    final drag = PlaneResizeDrag.begin('p', PlaneHandle.maxMax, small,
        ray: camera.screenPointToRay(screen(camera, 0.5, 40), _size), camera: camera, viewSize: _size)!;
    expect(drag.extentAt(camera.screenPointToRay(screen(camera, -9, 41), _size))!.width, 0.5);
    expect(drag.extentAt(camera.screenPointToRay(screen(camera, 3, 41), _size))!.width, closeTo(3, 1e-2));

    final near = (_above(perspective: false)..halfHeight = 0.4).cameraFor(_size);
    final close = PlaneResizeDrag.begin('p', PlaneHandle.maxX, small,
        ray: near.screenPointToRay(screen(near, 0.5, 0), _size), camera: near, viewSize: _size)!;
    expect(close.extentAt(near.screenPointToRay(screen(near, -1, 0), _size))!.width, closeTo(kPlaneMinSide, 1e-9));
  });

  test('zoomed in further than single precision goes, nothing is taken', () {
    final camera = (_above()..distance = 0.4).cameraFor(_size);
    final ray = camera.screenPointToRay(const Offset(200, 200), _size);
    expect(ray.direction.z.isFinite, isFalse, reason: 'the case this is for');
    expect(PlaneResizeDrag.begin('p', PlaneHandle.maxX, _flat(), ray: ray, camera: camera, viewSize: _size), isNull);
  });

  test('a pointer past the horizon of the plane moves nothing', () {
    final camera = _above(tip: 1.3).cameraFor(_size);
    final plane = _flat();
    final corner = worldToScreen(camera, _size, plane.pointAt(25, 10))!;
    final drag = PlaneResizeDrag.begin('p', PlaneHandle.maxMax, plane,
        ray: camera.screenPointToRay(corner, _size), camera: camera, viewSize: _size)!;
    final answers = [for (var y = 0.0; y <= 400; y += 10) drag.extentAt(camera.screenPointToRay(Offset(200, y), _size))];
    expect(answers, contains(isNull));
    expect(answers.whereType<PlaneExtent>().every((e) => e.width < 1e5 && e.height < 1e5), isTrue);
  });

  test('a jump towards the viewer past where an orthographic view begins is followed', () {
    final view = _above(tip: 1.0, perspective: false);
    final plane = _flat();
    view.madePlaneCorners = plane.corners.toList();
    final camera = view.cameraFor(_size);
    Offset screen(double x, double y) => worldToScreen(camera, _size, plane.pointAt(x, y))!;
    final drag = PlaneResizeDrag.begin('p', PlaneHandle.minY, plane,
        ray: camera.screenPointToRay(screen(10, -10), _size), camera: camera, viewSize: _size)!;
    final perMm = screen(10, -11) - screen(10, -10);
    final sizes = [for (final mm in [100, 1000, 5000]) drag.extentAt(camera.screenPointToRay(screen(10, -10) + perMm * mm.toDouble(), _size))?.minY];
    for (final (i, mm) in [100, 1000, 5000].indexed) {
      expect(sizes[i], closeTo(-10 - mm, mm * 0.01));
    }
  });

  test('the distance to the border is in pixels on the screen, also of a plane seen at a slant', () {
    for (final tip in [0.0, 1.1]) {
      final camera = _above(tip: tip).cameraFor(_size);
      final plane = _flat(const PlaneExtent(-10, -10, 10, 10));
      for (final (x, y) in [(9.0, 0.0), (0.0, 8.5), (-9.5, 3.0), (0.0, 0.0)]) {
        final at = worldToScreen(camera, _size, plane.pointAt(x, y))!;
        // The same, by brute force along the four sides.
        var least = double.infinity;
        for (var i = 0; i <= 2000; i++) {
          final s = -10 + i / 100;
          for (final p in [(s, -10.0), (s, 10.0), (-10.0, s), (10.0, s)]) {
            least = math.min(least, (worldToScreen(camera, _size, plane.pointAt(p.$1, p.$2))! - at).distance);
          }
        }
        expect(planeBorderDistancePx(camera, _size, plane, plane.pointAt(x, y)), closeTo(least, 0.05), reason: '$tip $x $y');
      }
    }
  });

  group('in the viewport', () {
    BodyMeshDto square({bool planar = true}) => BodyMeshDto(
      bodyId: 'body-1',
      source: 'computed',
      mesh: MeshDto(
        faceIsPlanar: [planar],
        vertices: [
          [-8, -8, 0], [8, -8, 0], [8, 8, 0], [-8, 8, 0], //
        ],
        normals: List.filled(4, [0, 0, 1]),
        triangleIndices: [
          [0, 1, 2],
          [0, 2, 3],
        ],
        faceIds: [0, 0],
      ),
    );
    final body = square(), curvedBody = square(planar: false);
    const extent = PlaneExtent(-10, -10, 10, 10);
    late List<(String, PlaneExtent)> resized;
    late List<String> taps;

    setUp(() {
      resized = [];
      taps = [];
      PartViewportState.debugWorkWithoutGpu = true;
    });
    tearDown(() => PartViewportState.debugWorkWithoutGpu = false);

    Future<PartViewportState> pump(
      WidgetTester tester, {
      GlobalKey<PartViewportState>? key,
      String? resizable = 'plane',
      bool selectionMode = false,
      bool planesFirst = false,
      Map<String, ResolvedPlaneGeometry>? planes,
      vm.Matrix4? focus,
      void Function(vm.Vector3 origin, vm.Vector3 normal)? onSection,
      bool curved = false,
    }) async {
      final state = key ?? GlobalKey<PartViewportState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 400,
                height: 400,
                child: PartViewport(
                  key: state,
                  bodies: [curved ? curvedBody : body],
                  selectedPlane: null,
                  hiddenReferencePlanes: kAllReferencePlanes,
                  hiddenOriginItems: const {'origin', 'x', 'y', 'z'},
                  onPlaneTap: (_) => taps.add('origin plane'),
                  onBackgroundTap: () => taps.add('background'),
                  onCreatePlaneTap: (id) => taps.add('plane $id'),
                  onSelectionToggle: (e) => taps.add('select ${e.kind.name}'),
                  onClearSelection: () => taps.add('clear'),
                  selectionMode: selectionMode,
                  planesFirst: planesFirst,
                  createPlanes: planes ?? {'plane': _flat(extent, 1)},
                  resizablePlaneFeatureId: resizable,
                  onPlaneResized: (id, extent) => resized.add((id, extent)),
                  focusWorldTransformMatrix: focus,
                  sectionPlacementActive: onSection != null,
                  onSectionPlacementTap: onSection,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      return state.currentState!;
    }

    List<Object> view(PartViewportState s) => [s.debugCameraTarget.clone(), s.debugCameraDistance, s.debugCameraOrientation.toString()];

    for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
      for (final selectionMode in [false, true]) {
        for (final placed in [null, focus]) {
          testWidgets('$kind, selection mode $selectionMode, placed ${placed != null}: a corner is dragged, nothing turns or is selected', (tester) async {
            final state = await pump(tester, selectionMode: selectionMode, focus: placed);
            expect(find.byKey(const ValueKey('plane-handles')), findsOneWidget);
            final before = view(state);
            final corner = state.debugPlaneHandlePlaces[PlaneHandle.maxMax]!;
            final pointer = await tester.startGesture(corner, kind: kind);
            await tester.pump();
            await pointer.moveBy(const Offset(12, 0));
            await pointer.moveBy(const Offset(12, -8));
            await tester.pump();
            final moved = state.debugPlaneHandlePlaces;
            expect((moved[PlaneHandle.maxMax]! - corner - const Offset(24, -8)).distance, lessThan(0.5), reason: 'under the pointer');
            expect(resized, isEmpty, reason: 'told when it is let go of');
            await pointer.up();
            await tester.pump(const Duration(milliseconds: 400));
            expect(resized, hasLength(1));
            expect(resized.single.$1, 'plane');
            expect((resized.single.$2.minX, resized.single.$2.minY), (-10, -10));
            expect(resized.single.$2, isNot(extent));
            expect(view(state), before);
            expect(taps, isEmpty);
            expect(state.debugActiveTouchCount, 0);
            expect(state.debugPlaneResizeExtent, isNull);
          });
        }
      }
    }

    testWidgets('a press on a handle that does not move changes nothing', (tester) async {
      final state = await pump(tester);
      await tester.tapAt(state.debugPlaneHandlePlaces[PlaneHandle.minMin]!);
      await tester.pump(const Duration(milliseconds: 400));
      expect(resized, isEmpty);
      expect(taps, isEmpty);
    });

    testWidgets('a drag beside the handles still turns the view, and there are none without a plane to size', (tester) async {
      final key = GlobalKey<PartViewportState>();
      final state = await pump(tester, key: key);
      final corner = state.debugPlaneHandlePlaces[PlaneHandle.minMin]!;
      var before = view(state);
      await tester.dragFrom(const Offset(200, 200), const Offset(40, 0));
      await tester.pump();
      expect(view(state), isNot(before));
      await pump(tester, key: key, resizable: null);
      expect(find.byKey(const ValueKey('plane-handles')), findsNothing);
      before = view(state);
      await tester.dragFrom(corner, const Offset(40, 0));
      await tester.pump();
      expect(view(state), isNot(before));
      expect(resized, isEmpty);
    });

    testWidgets('a second finger zooms, whichever lifts first, and none is left behind', (tester) async {
      final state = await pump(tester);
      final first = await tester.startGesture(state.debugPlaneHandlePlaces[PlaneHandle.maxMax]!, pointer: 1);
      await first.moveBy(const Offset(10, 0));
      double apart() => (state.debugScreenOf(vm.Vector3(5, 0, 0))! - state.debugScreenOf(vm.Vector3.zero())!).distance;
      final before = apart();
      final second = await tester.startGesture(const Offset(40, 360), pointer: 2);
      await second.moveBy(const Offset(60, -60));
      await tester.pump();
      expect(apart(), isNot(closeTo(before, 1)));
      await second.up();
      await tester.pump();
      expect(state.debugPlaneResizeExtent, isNotNull, reason: 'only its own finger ends a drag');
      await first.up();
      await tester.pump();
      expect(resized, hasLength(1));
      expect(state.debugActiveTouchCount, 0);

      // A finger that comes down on a handle as the second of a pinch does not take it.
      final one = await tester.startGesture(const Offset(40, 360), pointer: 3);
      final two = await tester.startGesture(state.debugPlaneHandlePlaces[PlaneHandle.maxMax]!, pointer: 4);
      await tester.pump();
      expect(state.debugPlaneResizeExtent, isNull);
      await two.up();
      await one.up();
      await tester.pump();
      expect(state.debugActiveTouchCount, 0);
    });

    testWidgets('a cancelled pointer ends the drag', (tester) async {
      final state = await pump(tester);
      final pointer = await tester.startGesture(state.debugPlaneHandlePlaces[PlaneHandle.maxMax]!);
      await pointer.moveBy(const Offset(20, 0));
      await pointer.cancel();
      await tester.pump();
      expect(state.debugPlaneResizeExtent, isNull);
      expect(state.debugActiveTouchCount, 0);
      final before = view(state);
      await tester.dragFrom(const Offset(200, 200), const Offset(40, 0));
      await tester.pump();
      expect(view(state), isNot(before));
    });

    testWidgets('the plane going away in the middle of a drag ends it, and nothing is sent', (tester) async {
      final key = GlobalKey<PartViewportState>();
      for (final gone in [true, false]) {
        final state = await pump(tester, key: key);
        final pointer = await tester.startGesture(state.debugPlaneHandlePlaces[PlaneHandle.maxMax]!);
        await pointer.moveBy(const Offset(20, 0));
        await pump(tester, key: key, planes: gone ? const {} : null, resizable: gone ? 'plane' : null);
        expect(state.debugPlaneResizeExtent, isNull);
        await pointer.up();
        await tester.pump(const Duration(milliseconds: 400));
        expect(resized, isEmpty);
        expect(state.debugActiveTouchCount, 0);
      }
    });

    testWidgets('a face behind a plane is picked through it, the plane by its border and over nothing', (tester) async {
      final state = await pump(tester, selectionMode: true, resizable: null);
      Offset screen(double x, double y) => state.debugScreenOf(vm.Vector3(x, y, 1))!;
      final corner = screen(10, 0);
      HoverHit? at(Offset p) => state.debugHitAt(p);
      expect(at(const Offset(200, 200))!.entity.kind, SelectionEntityKind.face);
      expect(at(corner + const Offset(-4, 0))!.entity.kind, SelectionEntityKind.createPlane);
      // 9 of 10 mm out: past the body, more than 12 px in from the border.
      expect(at(screen(0, 8.6))!.entity.kind, SelectionEntityKind.createPlane);
      expect(at(corner + const Offset(6, 0)), isNull);
    });

    testWidgets('the same with a tap in Orbit, and a plane that is asked for is picked all over', (tester) async {
      final key = GlobalKey<PartViewportState>();
      await pump(tester, key: key, resizable: null);
      await tester.tapAt(const Offset(200, 200), kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 400));
      expect(taps, ['background']);
      taps.clear();
      await pump(tester, key: key, resizable: null, planesFirst: true);
      await tester.tapAt(const Offset(200, 200), kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 400));
      expect(taps, ['plane plane']);
    });

    testWidgets('a section is put on what is nearest where it is tapped, not on a plane behind the face', (tester) async {
      final key = GlobalKey<PartViewportState>();
      late double z;
      for (final (height, onFace, onBorder) in [(-3.0, 0.0, 0.0), (3.0, 3.0, 3.0)]) {
        final state = await pump(tester,
            key: key, resizable: null, planesFirst: true, planes: {'plane': _flat(const PlaneExtent(-7, -7, 7, 7), height)}, onSection: (origin, _) => z = origin.z);
        for (final (x, y, wanted) in [(0.0, 0.0, onFace), (-6.8, 0.0, onBorder)]) {
          z = double.nan;
          await tester.tapAt(state.debugScreenOf(vm.Vector3(x, y, height))!);
          await tester.pump(const Duration(milliseconds: 400));
          expect(z, closeTo(wanted, 1e-3), reason: 'plane at $height, tapped at $x');
        }
      }
    });

    testWidgets('while a section is placed, a click on a curved face with a plane behind it does nothing', (tester) async {
      var placed = 0;
      final state = await pump(tester, resizable: null, planesFirst: true, curved: true, planes: {'plane': _flat(extent, -3)}, onSection: (_, __) => placed++);
      await tester.tapAt(state.debugScreenOf(vm.Vector3.zero())!, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 400));
      expect(placed, 0);
      expect(taps, isEmpty);
    });
  });
}
