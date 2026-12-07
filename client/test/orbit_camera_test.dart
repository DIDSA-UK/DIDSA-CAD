import 'dart:math' as math;
import 'dart:ui' show Offset, Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/viewport3d/orbit_camera.dart';
import 'package:didsa_cad_client/viewport3d/orthographic_camera.dart';

void main() {
  const size = Size(400, 300);

  test('cameraFor places the camera at distance from target along the default direction', () {
    final camera = OrbitCamera();
    final perspective = camera.cameraFor(size);

    expect(camera.target, vm.Vector3.zero());
    expect((perspective.position - camera.target).length, closeTo(camera.distance, 1e-4));
  });

  test('isometricOrientation is now the same view as the default cold-start orientation', () {
    final defaultCamera = OrbitCamera();
    final isometricCamera = OrbitCamera()..orientation = OrbitCamera.isometricOrientation();
    expect(
      (defaultCamera.orientation.rotated(vm.Vector3(1, 2, 3)) -
              isometricCamera.orientation.rotated(vm.Vector3(1, 2, 3)))
          .length,
      closeTo(0, 1e-6),
    );
  });

  /// On-device feedback + a numeric calibration round: the default/isometric
  /// orientation must match what actually renders as screen-right/up (the
  /// on-screen triad, `triad.dart`'s `triadAxes`) - not just be internally
  /// self-consistent with [OrbitCamera.right]/[OrbitCamera.up] themselves,
  /// which are the camera's own *local-frame* vectors and (confirmed by
  /// deriving `triadAxes`' formula algebraically) read a *different* sign
  /// for "right" from what the triad actually displays. A previous round's
  /// camera rewrite passed its own self-consistency tests but still looked
  /// mirrored on-device for exactly this reason - this test reproduces
  /// `triadAxes`' own formula directly instead, so a regression here would
  /// have been caught the same way the on-device confidence test caught it.
  ///
  /// **2026-07-22**: `triadRight`'s own formula changed from
  /// `camera.up.cross(forward)` to `forward.cross(camera.up)` - see
  /// `orthographic_camera.dart`'s `correctedLookAt` doc comment for the full
  /// story (flutter_scene's own `PerspectiveCamera` had a confirmed,
  /// genuine left-right mirror baked into its view-matrix construction;
  /// `triad.dart`'s `triadAxes`, which this test reproduces, now uses the
  /// corrected formula to match the corrected renderer).
  ///
  /// **Same day, re-calibrated a second time**: `_isometricOrientation`'s
  /// own values were replaced with a fresh on-device reading captured
  /// against the now-fixed renderer (see that function's own doc comment
  /// for the exact captured text) rather than kept as a same-picture-as-
  /// before restoration - the expected values below are that reading's own
  /// right/up columns directly, not re-derived from the pre-investigation
  /// numbers.
  test('the default/isometric orientation matches the on-screen triad exactly', () {
    final camera = OrbitCamera();
    final towardCamera = (camera.position - camera.target).normalized();
    final forward = -towardCamera;
    final triadRight = forward.cross(camera.up).normalized();
    final triadUp = triadRight.cross(forward).normalized();

    void expectAxis(vm.Vector3 axis, double expectedRight, double expectedUp) {
      expect(axis.dot(triadRight), closeTo(expectedRight, 0.01));
      expect(axis.dot(triadUp), closeTo(expectedUp, 0.01));
    }

    // Values confirmed against the user's own on-device readout during the
    // 2026-07-22 re-calibration round (X: right=0.71 up=-0.41, Y:
    // right=-0.00 up=0.82, Z: right=-0.71 up=-0.41).
    expectAxis(vm.Vector3(1, 0, 0), 0.71, -0.41);
    expectAxis(vm.Vector3(0, 1, 0), 0.0, 0.82);
    expectAxis(vm.Vector3(0, 0, 1), -0.71, -0.41);
  });

  test('orbitByScreenDelta moves the camera position when dragging right', () {
    final camera = OrbitCamera();
    final initialPosition = camera.cameraFor(size).position.clone();

    camera.orbitByScreenDelta(50, 0);

    expect(camera.cameraFor(size).position, isNot(initialPosition));
  });

  test('orbitByScreenDelta is an exact sign-flip: an equal and opposite drag exactly undoes it', () {
    // Whether "dragging right swings the camera right" (vs. left) is the
    // real-device "does this feel natural" judgment the project brief
    // calls out as needing hands-on confirmation, not something a unit
    // test can settle - but it can confirm the fix is a clean negation
    // (same magnitude, opposite direction) and nothing else. Tested as two
    // separate single-axis drags (rather than one combined horizontal +
    // vertical drag) because pitch is applied about the camera's *current*
    // right axis, which a yaw also rotates - so only a pure horizontal or
    // pure vertical drag, on its own, is guaranteed to exactly invert.
    // vector_math's Quaternion/Vector3 are backed by Float32List (32-bit
    // floats, ~7 significant decimal digits) - on coordinates around 18-30
    // in magnitude that's an absolute rounding noise floor around 1e-6,
    // so the tolerance here is 1e-4 (comfortably above that noise, but far
    // tighter than any real cancellation bug would produce).
    final horizontalOnly = OrbitCamera();
    final initialPosition = horizontalOnly.cameraFor(size).position.clone();
    horizontalOnly.orbitByScreenDelta(50, 0);
    horizontalOnly.orbitByScreenDelta(-50, 0);
    expect(horizontalOnly.cameraFor(size).position.x, closeTo(initialPosition.x, 1e-4));
    expect(horizontalOnly.cameraFor(size).position.y, closeTo(initialPosition.y, 1e-4));
    expect(horizontalOnly.cameraFor(size).position.z, closeTo(initialPosition.z, 1e-4));

    final verticalOnly = OrbitCamera();
    verticalOnly.orbitByScreenDelta(0, -30);
    verticalOnly.orbitByScreenDelta(0, 30);
    expect(verticalOnly.cameraFor(size).position.x, closeTo(initialPosition.x, 1e-4));
    expect(verticalOnly.cameraFor(size).position.y, closeTo(initialPosition.y, 1e-4));
    expect(verticalOnly.cameraFor(size).position.z, closeTo(initialPosition.z, 1e-4));
  });

  test('horizontal orbit always swings about the camera\'s own current up axis, leaving it unchanged', () {
    // Real-device bug: a horizontal drag yawed about the *fixed* world-up
    // axis, which only swings the view the way the drag visually suggests
    // while the camera is still close to right-side-up - once orbited past
    // vertical (the model reads as upside-down), the same drag swings the
    // opposite way on-screen. Yawing about the camera's own *current* up
    // axis instead fixes this structurally rather than via a special-cased
    // sign flip: rotating about a vector can never move that vector, so a
    // pure horizontal drag (dyPixels = 0) must leave [up] exactly fixed,
    // at any orientation - right-side-up or upside-down alike - which is
    // exactly the "still feels horizontal from here" guarantee needed.
    final rightSideUp = OrbitCamera();
    final upBeforeRightSideUp = rightSideUp.cameraFor(size).up.clone();
    rightSideUp.orbitByScreenDelta(50, 0);
    final upAfterRightSideUp = rightSideUp.cameraFor(size).up;
    expect(upAfterRightSideUp.x, closeTo(upBeforeRightSideUp.x, 1e-4));
    expect(upAfterRightSideUp.y, closeTo(upBeforeRightSideUp.y, 1e-4));
    expect(upAfterRightSideUp.z, closeTo(upBeforeRightSideUp.z, 1e-4));

    final upsideDown = OrbitCamera();
    while (upsideDown.cameraFor(size).up.dot(vm.Vector3(0, 1, 0)) >= 0) {
      upsideDown.orbitByScreenDelta(0, -50); // pure vertical drag, tips it past the pole
    }
    expect(upsideDown.cameraFor(size).up.dot(vm.Vector3(0, 1, 0)), lessThan(0));

    final upBeforeUpsideDown = upsideDown.cameraFor(size).up.clone();
    upsideDown.orbitByScreenDelta(50, 0);
    final upAfterUpsideDown = upsideDown.cameraFor(size).up;
    expect(upAfterUpsideDown.x, closeTo(upBeforeUpsideDown.x, 1e-4));
    expect(upAfterUpsideDown.y, closeTo(upBeforeUpsideDown.y, 1e-4));
    expect(upAfterUpsideDown.z, closeTo(upBeforeUpsideDown.z, 1e-4));
  });

  test('orbiting continuously past where the old azimuth/elevation camera used to clamp keeps rotating smoothly', () {
    // A previous azimuth/elevation implementation clamped elevation just
    // shy of the poles and froze there - this is exactly the "gets stuck"
    // bug being fixed. Drive enough cumulative pitch to go well past a
    // single pole (more than pi radians) and confirm the camera keeps
    // producing valid, normally-oriented views the whole way, rather than
    // freezing once some fixed elevation is reached.
    final camera = OrbitCamera();
    var sawDistinctPositions = 0;
    vm.Vector3? lastPosition;
    for (var i = 0; i < 400; i++) {
      camera.orbitByScreenDelta(0, -50); // keep dragging up, tilting further overhead each step
      final position = camera.cameraFor(size).position;

      expect(position.x.isNaN, isFalse);
      expect(position.y.isNaN, isFalse);
      expect(position.z.isNaN, isFalse);
      expect((position - camera.target).length, closeTo(camera.distance, 1e-3));

      final camera2 = camera.cameraFor(size);
      // up must stay a unit vector orthogonal to the view direction at
      // every step - this is exactly what breaks down at a pole for a
      // fixed-world-up, look-at-style camera.
      final direction = (camera2.position - camera.target).normalized();
      expect(camera2.up.length, closeTo(1, 1e-3));
      expect(camera2.up.dot(direction), closeTo(0, 1e-3));

      if (lastPosition == null || (position - lastPosition).length > 1e-6) {
        sawDistinctPositions++;
      }
      lastPosition = position;
    }
    // 400 steps * 0.5 rad/step (50px * 0.01 sensitivity) is over 200
    // radians of cumulative pitch - if the camera ever got stuck (the old
    // clamp behavior), positions would stop changing partway through.
    expect(sawDistinctPositions, 400);
  });

  test('panByScreenDelta moves the target without changing distance', () {
    final camera = OrbitCamera();
    final initialDistance = camera.distance;

    camera.panByScreenDelta(10, 5);

    expect(camera.target, isNot(vm.Vector3.zero()));
    expect(camera.distance, initialDistance);
  });

  test('panByScreenDelta moves the target in opposite directions for opposite horizontal drags', () {
    // Regression test for the real-device bug where left/right pan was
    // inverted - confirm a leftward and a rightward drag move the target
    // along the camera's right axis in opposite directions.
    final leftDrag = OrbitCamera();
    leftDrag.panByScreenDelta(-10, 0);
    final rightDrag = OrbitCamera();
    rightDrag.panByScreenDelta(10, 0);

    expect(leftDrag.target, isNot(rightDrag.target));
    expect(leftDrag.target.x.sign, isNot(rightDrag.target.x.sign));
  });

  test(
      'panByScreenDelta scales down with fovRadiansY the same way it used to scale down with distance '
      'under the old dolly zoom (bug fix: on-device feedback, immediately after Item 6, "pan feels '
      'hyper sensitive" - panByScreenDelta used to scale by raw distance, which the old dolly zoom kept '
      'shrinking as the user zoomed in; Item 6 stopped touching distance on zoom, so pan sensitivity '
      'stayed frozen at whatever distance was last framed to, regardless of how zoomed-in the view '
      'looked)', () {
    final camera = OrbitCamera()..isPerspective = true;
    camera.panByScreenDelta(10, 5);
    final unzoomedTarget = camera.target.clone();

    final zoomedIn = OrbitCamera()..isPerspective = true;
    zoomedIn.zoomFovTowardScreenPoint(0.5, Offset(size.width / 2, size.height / 2), size);
    zoomedIn.panByScreenDelta(10, 5);

    expect(zoomedIn.target.length, lessThan(unzoomedTarget.length));
  });

  test(
      'panByScreenDelta scales with halfHeight in orthographic mode the same way, so pan sensitivity '
      'tracks orthographic zoom too', () {
    final camera = OrbitCamera()..isPerspective = false;
    camera.panByScreenDelta(10, 5);
    final unzoomedTarget = camera.target.clone();

    final zoomedIn = OrbitCamera()..isPerspective = false;
    zoomedIn.zoomHalfHeightTowardScreenPoint(0.5, Offset(size.width / 2, size.height / 2), size);
    zoomedIn.panByScreenDelta(10, 5);

    expect(zoomedIn.target.length, lessThan(unzoomedTarget.length));
  });

  test(
      'panByScreenDelta matches its own pre-Item-6 distance-scaled formula exactly at default zoom - '
      'the fix must be a no-op at the default FOV/halfHeight, only diverging once the user actually '
      'zooms', () {
    final perspective = OrbitCamera()..isPerspective = true;
    final perspectiveOld = OrbitCamera()..isPerspective = true;
    perspective.panByScreenDelta(10, 5);
    perspectiveOld.target = perspectiveOld.target -
        perspectiveOld.right * (10 * OrbitCamera.panSensitivityPerDistance * perspectiveOld.distance) +
        perspectiveOld.up * (5 * OrbitCamera.panSensitivityPerDistance * perspectiveOld.distance);
    expect((perspective.target - perspectiveOld.target).length, closeTo(0, 1e-9));

    final ortho = OrbitCamera()..isPerspective = false;
    final orthoOld = OrbitCamera()..isPerspective = false;
    ortho.panByScreenDelta(10, 5);
    orthoOld.target = orthoOld.target -
        orthoOld.right * (10 * OrbitCamera.panSensitivityPerDistance * orthoOld.distance) +
        orthoOld.up * (5 * OrbitCamera.panSensitivityPerDistance * orthoOld.distance);
    expect((ortho.target - orthoOld.target).length, closeTo(0, 1e-9));
  });

  group(
      '_applyPinchPan / pinch-zoom (bug fix: on-device feedback, immediately after Item 6: "pinch to '
      'zoom does not function at all" - the old zoomByFactor(distance) pinch call had literally zero '
      'visual effect in orthographic mode, the app\'s own default view, once orthographicCameraFor '
      'started reading halfHeight directly instead of deriving it from distance)', () {
    test('zoomHalfHeightTowardScreenPoint (orthographic pinch\'s new target) actually changes halfHeight, '
        'unlike the old zoomByFactor(distance) call which changed a field orthographicCameraFor no '
        'longer reads at all', () {
      final camera = OrbitCamera()..isPerspective = false;
      final halfHeightBefore = camera.halfHeight;
      final distanceBefore = camera.distance;

      camera.zoomHalfHeightTowardScreenPoint(0.5, Offset(size.width / 2, size.height / 2), size);

      expect(camera.halfHeight, isNot(halfHeightBefore));
      expect(camera.distance, distanceBefore);
      final rendered = camera.cameraFor(size) as OrthographicCamera;
      expect(rendered.halfHeight, camera.halfHeight);
    });
  });

  test('zoomByFactor scales distance and is clamped to the min/max range', () {
    final camera = OrbitCamera();

    camera.zoomByFactor(2.0);
    expect(camera.distance, 160);

    camera.zoomByFactor(1000);
    expect(camera.distance, camera.maxDistance);

    camera.zoomByFactor(0.00001);
    expect(camera.distance, camera.minDistance);
  });

  group(
      'zoomTowardScreenPoint (on-device feedback: zooming in on a Body\'s corner lost it from view "far '
      'too soon" - scroll-wheel zoom always dollying straight toward target, with no idea where on '
      'screen the cursor even was, swept anything off-axis toward the frame edge)', () {
    test('zooming toward the exact screen centre matches zoomByFactor closely - the centre ray already '
        'passes through target, so the cursor-anchor point IS (up to the same floating-point '
        'view-matrix-inversion/unprojection noise every other screenPointToRay call site already '
        'tolerates) target, and nudging target toward itself is a near-no-op', () {
      final zoomByFactorCamera = OrbitCamera()..zoomByFactor(0.5);
      final towardCentreCamera = OrbitCamera()
        ..zoomTowardScreenPoint(0.5, Offset(size.width / 2, size.height / 2), size);

      expect(towardCentreCamera.distance, closeTo(zoomByFactorCamera.distance, 1e-9));
      expect((towardCentreCamera.target - zoomByFactorCamera.target).length, lessThan(1e-2));
      expect(towardCentreCamera.target.length, lessThan(1e-2));
    });

    test('zooming in toward an off-centre screen point slides target toward that point, not just '
        'toward the old target - the actual fix: an off-axis feature (a corner) now grows under the '
        'cursor instead of sweeping off screen', () {
      final camera = OrbitCamera();
      final targetBefore = camera.target.clone();
      final distanceBefore = camera.distance;

      // Off to the corner of the viewport, not the centre.
      camera.zoomTowardScreenPoint(0.9, const Offset(50, 40), size);

      expect(camera.distance, closeTo(distanceBefore * 0.9, 1e-6));
      expect(camera.target, isNot(targetBefore), reason: 'target must move toward the cursor, unlike zoomByFactor');
    });

    test('repeated zoom-in ticks toward the same off-centre point converge target closer to that '
        'point\'s own ray each time, rather than leaving it pinned at the original target', () {
      final camera = OrbitCamera();
      const point = Offset(50, 40);
      final ray = camera.cameraFor(size).screenPointToRay(point, size);
      final rayDirection = ray.direction.normalized();

      double distanceToRay(vm.Vector3 p) {
        final toPoint = p - ray.origin;
        final along = toPoint.dot(rayDirection);
        final closest = ray.origin + rayDirection * along;
        return (p - closest).length;
      }

      final distBefore = distanceToRay(camera.target);
      camera.zoomTowardScreenPoint(0.9, point, size);
      final distAfterOneTick = distanceToRay(camera.target);
      camera.zoomTowardScreenPoint(0.9, point, size);
      final distAfterTwoTicks = distanceToRay(camera.target);

      expect(distAfterOneTick, lessThan(distBefore));
      expect(distAfterTwoTicks, lessThan(distAfterOneTick));
    });

    test('zooming out from an off-centre point slides target away from it - the symmetric zoom-out '
        'counterpart', () {
      final camera = OrbitCamera();
      final targetBefore = camera.target.clone();

      camera.zoomTowardScreenPoint(1.1, const Offset(50, 40), size);

      expect(camera.distance, closeTo(80 * 1.1, 1e-6));
      expect(camera.target, isNot(targetBefore));
    });

    test('is a no-op on target once already clamped at minDistance/maxDistance, same as zoomByFactor - '
        'never drifts target once zoom itself can go no further', () {
      final camera = OrbitCamera()..zoomByFactor(1000); // clamp to maxDistance
      final targetAtMax = camera.target.clone();
      camera.zoomTowardScreenPoint(1000, const Offset(50, 40), size);
      expect(camera.distance, camera.maxDistance);
      expect(camera.target, targetAtMax);

      final atMin = OrbitCamera()..zoomByFactor(0.00001); // clamp to minDistance
      final targetAtMin = atMin.target.clone();
      atMin.zoomTowardScreenPoint(0.00001, const Offset(50, 40), size);
      expect(atMin.distance, atMin.minDistance);
      expect(atMin.target, targetAtMin);
    });
  });

  group(
      'zoomFovTowardScreenPoint (Item 6: scroll-wheel zoom now narrows/widens fovRadiansY instead of '
      'dollying distance, so distance stays untouched and the camera itself never moves)', () {
    test('leaves distance untouched - the whole point of Item 6\'s lens zoom over the old dolly zoom', () {
      final camera = OrbitCamera();
      final distanceBefore = camera.distance;

      camera.zoomFovTowardScreenPoint(0.5, const Offset(50, 40), size);

      expect(camera.distance, distanceBefore);
    });

    test('zooming toward the exact screen centre matches applying scaleFactor to fovRadiansY directly - '
        'the centre ray already passes through target, so the cursor-anchor point IS (up to floating-'
        'point noise) target, and nudging target toward itself is a near-no-op', () {
      final camera = OrbitCamera();
      final fovBefore = camera.fovRadiansY;

      camera.zoomFovTowardScreenPoint(0.5, Offset(size.width / 2, size.height / 2), size);

      expect(camera.fovRadiansY, closeTo(fovBefore * 0.5, 1e-9));
      expect(camera.target.length, lessThan(1e-2));
    });

    test('zooming in toward an off-centre screen point slides target toward that point, not just '
        'toward the old target - an off-axis feature (a corner) now grows under the cursor without '
        'the camera itself dollying through the scene', () {
      final camera = OrbitCamera();
      final targetBefore = camera.target.clone();
      final fovBefore = camera.fovRadiansY;

      camera.zoomFovTowardScreenPoint(0.9, const Offset(50, 40), size);

      expect(camera.fovRadiansY, closeTo(fovBefore * 0.9, 1e-6));
      expect(camera.target, isNot(targetBefore), reason: 'target must move toward the cursor, unlike a bare FOV scale');
    });

    test('repeated zoom-in ticks toward the same off-centre point converge target closer to that '
        'point\'s own ray each time, rather than leaving it pinned at the original target', () {
      final camera = OrbitCamera();
      const point = Offset(50, 40);
      final ray = camera.cameraFor(size).screenPointToRay(point, size);
      final rayDirection = ray.direction.normalized();

      double distanceToRay(vm.Vector3 p) {
        final toPoint = p - ray.origin;
        final along = toPoint.dot(rayDirection);
        final closest = ray.origin + rayDirection * along;
        return (p - closest).length;
      }

      final distBefore = distanceToRay(camera.target);
      camera.zoomFovTowardScreenPoint(0.9, point, size);
      final distAfterOneTick = distanceToRay(camera.target);
      camera.zoomFovTowardScreenPoint(0.9, point, size);
      final distAfterTwoTicks = distanceToRay(camera.target);

      expect(distAfterOneTick, lessThan(distBefore));
      expect(distAfterTwoTicks, lessThan(distAfterOneTick));
    });

    test('zooming out from an off-centre point slides target away from it - the symmetric zoom-out '
        'counterpart', () {
      final camera = OrbitCamera();
      final targetBefore = camera.target.clone();
      final fovBefore = camera.fovRadiansY;

      camera.zoomFovTowardScreenPoint(1.1, const Offset(50, 40), size);

      expect(camera.fovRadiansY, closeTo(fovBefore * 1.1, 1e-6));
      expect(camera.target, isNot(targetBefore));
    });

    test('is a no-op on target once already clamped at minFovRadiansY/maxFovRadiansY - never drifts '
        'target once zoom itself can go no further', () {
      final camera = OrbitCamera()..zoomFovTowardScreenPoint(0.00001, const Offset(50, 40), size);
      final targetAtMin = camera.target.clone();
      camera.zoomFovTowardScreenPoint(0.00001, const Offset(50, 40), size);
      expect(camera.fovRadiansY, camera.minFovRadiansY);
      expect(camera.target, targetAtMin);

      final atMax = OrbitCamera()..zoomFovTowardScreenPoint(1000, const Offset(50, 40), size);
      final targetAtMax = atMax.target.clone();
      atMax.zoomFovTowardScreenPoint(1000, const Offset(50, 40), size);
      expect(atMax.fovRadiansY, atMax.maxFovRadiansY);
      expect(atMax.target, targetAtMax);
    });
  });

  group(
      'zoomHalfHeightTowardScreenPoint (Item 6\'s orthographic counterpart to zoomFovTowardScreenPoint - '
      'narrows/widens halfHeight instead of dollying distance)', () {
    test('leaves distance untouched', () {
      final camera = OrbitCamera();
      final distanceBefore = camera.distance;

      camera.zoomHalfHeightTowardScreenPoint(0.5, const Offset(50, 40), size);

      expect(camera.distance, distanceBefore);
    });

    test('zooming toward the exact screen centre matches applying scaleFactor to halfHeight directly', () {
      final camera = OrbitCamera();
      final halfHeightBefore = camera.halfHeight;

      camera.zoomHalfHeightTowardScreenPoint(0.5, Offset(size.width / 2, size.height / 2), size);

      expect(camera.halfHeight, closeTo(halfHeightBefore * 0.5, 1e-9));
      expect(camera.target.length, lessThan(1e-2));
    });

    test('zooming in toward an off-centre screen point slides target toward that point', () {
      final camera = OrbitCamera();
      final targetBefore = camera.target.clone();
      final halfHeightBefore = camera.halfHeight;

      camera.zoomHalfHeightTowardScreenPoint(0.9, const Offset(50, 40), size);

      expect(camera.halfHeight, closeTo(halfHeightBefore * 0.9, 1e-6));
      expect(camera.target, isNot(targetBefore));
    });

    test('zooming out from an off-centre point slides target away from it', () {
      final camera = OrbitCamera();
      final targetBefore = camera.target.clone();
      final halfHeightBefore = camera.halfHeight;

      camera.zoomHalfHeightTowardScreenPoint(1.1, const Offset(50, 40), size);

      expect(camera.halfHeight, closeTo(halfHeightBefore * 1.1, 1e-6));
      expect(camera.target, isNot(targetBefore));
    });

    test('is a no-op on target once already clamped at minHalfHeight/maxHalfHeight', () {
      final camera = OrbitCamera()..zoomHalfHeightTowardScreenPoint(0.00001, const Offset(50, 40), size);
      final targetAtMin = camera.target.clone();
      camera.zoomHalfHeightTowardScreenPoint(0.00001, const Offset(50, 40), size);
      expect(camera.halfHeight, camera.minHalfHeight);
      expect(camera.target, targetAtMin);

      final atMax = OrbitCamera()..zoomHalfHeightTowardScreenPoint(1000, const Offset(50, 40), size);
      final targetAtMax = atMax.target.clone();
      atMax.zoomHalfHeightTowardScreenPoint(1000, const Offset(50, 40), size);
      expect(atMax.halfHeight, atMax.maxHalfHeight);
      expect(atMax.target, targetAtMax);
    });
  });

  test(
      'cameraFor/orthographicCameraFor read fovRadiansY/halfHeight directly - scroll-wheel zoom changes '
      'the rendered FOV/ortho scale without moving the camera position', () {
    final perspectiveCamera = OrbitCamera()..isPerspective = true;
    final positionBefore = perspectiveCamera.position.clone();
    perspectiveCamera.zoomFovTowardScreenPoint(0.5, Offset(size.width / 2, size.height / 2), size);
    final rendered = perspectiveCamera.cameraFor(size);
    expect(rendered, isA<FixedPerspectiveCamera>());
    expect((rendered as FixedPerspectiveCamera).fovRadiansY, perspectiveCamera.fovRadiansY);
    // Position tracks target+direction*distance, both of which zoomFovTowardScreenPoint at
    // exact screen-centre leaves untouched (target barely moves, distance never does).
    expect((rendered.position - positionBefore).length, lessThan(1e-2));

    final orthoCamera = OrbitCamera()..isPerspective = false;
    orthoCamera.zoomHalfHeightTowardScreenPoint(0.5, Offset(size.width / 2, size.height / 2), size);
    final renderedOrtho = orthoCamera.cameraFor(size);
    expect(renderedOrtho, isA<OrthographicCamera>());
    expect((renderedOrtho as OrthographicCamera).halfHeight, orthoCamera.halfHeight);
  });

  test('setZoomBoundsForRadius scales far/near clip and min/max distance to the body, re-clamping distance', () {
    final camera = OrbitCamera();

    camera.setZoomBoundsForRadius(10);
    // farClip = max(3000, radius * 4) = max(3000, 40) = 3000 for a small body.
    expect(camera.farClip, 3000);
    expect(camera.nearClip, closeTo(0.15, 1e-9)); // farClip / 20000
    expect(camera.minDistance, closeTo(0.3, 1e-9)); // nearClip * 2
    expect(camera.maxDistance, 200); // radius * _maxDistanceRadiusFactor (20)

    // Shrinking the bounds below the camera's current distance (80) must
    // pull it back in immediately, not leave it violating the new max.
    expect(camera.distance, 80);
    camera.setZoomBoundsForRadius(1);
    expect(camera.maxDistance, 20);
    expect(camera.distance, 20);
  });

  test('setZoomBoundsForRadius scales farClip past its floor for a large body', () {
    final camera = OrbitCamera();

    camera.setZoomBoundsForRadius(1000);
    // Bug fix: farClip must stay comfortably ahead of maxDistance (radius *
    // 20) - a target this far out plus its own bounding radius has to stay
    // inside the far clip plane from every orbit angle, or it vanishes the
    // moment the camera reaches the outer part of its allowed zoom-out
    // range. farClip = radius * 22, above the 1000 floor.
    expect(camera.farClip, 22000);
    expect(camera.farClip, greaterThan(camera.maxDistance + 1000));
    expect(camera.nearClip, closeTo(1.1, 1e-9)); // farClip / 20000
    expect(camera.minDistance, closeTo(2.2, 1e-9)); // nearClip * 2
  });

  test(
      'setZoomBoundsForRadius scales fovRadiansY/halfHeight bounds to the body too (Item 6), clamp-only - '
      'never resetting the user\'s current zoom just because the mesh resynced', () {
    final camera = OrbitCamera();
    final fovBefore = camera.fovRadiansY;
    final halfHeightBefore = camera.halfHeight;

    camera.setZoomBoundsForRadius(10);

    // Bounds narrow along with minDistance/maxDistance (10/200 for this radius).
    expect(camera.minFovRadiansY, lessThan(fovBefore));
    expect(camera.maxFovRadiansY, greaterThan(fovBefore));
    expect(camera.minHalfHeight, lessThan(halfHeightBefore));
    expect(camera.maxHalfHeight, greaterThan(halfHeightBefore));
    // Clamp-only: fovRadiansY/halfHeight themselves are untouched, since the
    // camera's default zoom already sat inside the new (still generous) bounds.
    expect(camera.fovRadiansY, fovBefore);
    expect(camera.halfHeight, halfHeightBefore);

    // Shrinking the bounds below the camera's current fovRadiansY/halfHeight
    // must pull them back in immediately, not leave them violating the new max.
    camera.setZoomBoundsForRadius(1);
    expect(camera.fovRadiansY, camera.maxFovRadiansY);
    expect(camera.halfHeight, camera.maxHalfHeight);
  });

  test('setZoomBoundsForRadius falls back to the fixed defaults for a non-positive radius on first use', () {
    final camera = OrbitCamera();

    camera.setZoomBoundsForRadius(0);

    expect(camera.minDistance, OrbitCamera.defaultMinDistance);
    expect(camera.maxDistance, OrbitCamera.defaultMaxDistance);
    expect(camera.nearClip, OrbitCamera.defaultNearClip);
    expect(camera.farClip, OrbitCamera.defaultFarClip);
  });

  // Bug fix ("zoom level changes when hiding/showing the only part in an
  // assembly"): a non-positive radius used to always collapse straight back
  // to the generic defaults above and re-clamp the camera's current distance
  // into them - correct the first time this is ever called (nothing real to
  // derive bounds from yet, covered by the test just above), but wrong once
  // real bounds are already known: that only happens when everything that
  // contributed to them went invisible (e.g. hiding an assembly's only
  // part), not when the geometry itself stopped existing.
  test('setZoomBoundsForRadius keeps the last real bounds when radius collapses to non-positive afterward', () {
    final camera = OrbitCamera()..setZoomBoundsForRadius(10, center: vm.Vector3(1, 2, 3));

    final minDistance = camera.minDistance;
    final maxDistance = camera.maxDistance;
    final nearClip = camera.nearClip;
    final farClip = camera.farClip;
    final sceneRadius = camera.sceneRadius;
    final sceneCenter = camera.sceneCenter;
    camera.distance = maxDistance;

    camera.setZoomBoundsForRadius(0);

    expect(camera.minDistance, minDistance);
    expect(camera.maxDistance, maxDistance);
    expect(camera.nearClip, nearClip);
    expect(camera.farClip, farClip);
    expect(camera.sceneRadius, sceneRadius);
    expect(camera.sceneCenter, sceneCenter);
    // The whole point of the fix: a non-positive radius must never re-clamp
    // the camera's current distance either, once real bounds already exist.
    expect(camera.distance, maxDistance);

    // Real geometry becoming visible again immediately recomputes real
    // bounds, same as if the non-positive call in between never happened.
    camera.setZoomBoundsForRadius(20, center: vm.Vector3(4, 5, 6));
    expect(camera.sceneRadius, 20);
    expect(camera.sceneCenter, vm.Vector3(4, 5, 6));
  });

  // Bug fix (on-device feedback: "when zooming very close to a body and the
  // body gets too close to the camera, the body gets clipped... the
  // engineer may want to inspect very small details"): effectiveNearClip
  // must shrink well past the static, radius-derived nearClip once the
  // camera is actually zoomed in close, since that static value alone left
  // large bodies impossible to inspect up close - see that getter's own
  // doc comment.
  group('effectiveNearClip', () {
    test('tightens well past the static nearClip once zoomed in close on a large body', () {
      final camera = OrbitCamera()..setZoomBoundsForRadius(1000);
      // From the "large body" test above: nearClip = 1.1, minDistance = 2.2.
      expect(camera.nearClip, closeTo(1.1, 1e-9));

      camera.distance = camera.minDistance;
      // distance / 20000 = 2.2 / 20000 = 0.00011 - far tighter than the
      // static nearClip (1.1) the old, unfixed behaviour was stuck with.
      expect(camera.effectiveNearClip, closeTo(0.00011, 1e-9));
      expect(camera.effectiveNearClip, lessThan(camera.nearClip));
    });

    test('never exceeds the static nearClip, even zoomed all the way out', () {
      final camera = OrbitCamera()..setZoomBoundsForRadius(1000);

      camera.distance = camera.maxDistance;
      // distance / 20000 = 20000 / 20000 = 1.0, which is actually *less*
      // than the static nearClip (1.1) here too - min() keeps whichever is
      // smaller, so a normal zoomed-out view is only ever unaffected or
      // tightened, never loosened past the old value.
      expect(camera.effectiveNearClip, lessThanOrEqualTo(camera.nearClip));
    });

    test('never goes below the absolute floor, however close the camera gets', () {
      final camera = OrbitCamera()..setZoomBoundsForRadius(1000);

      camera.distance = 0;
      expect(camera.effectiveNearClip, greaterThan(0));
    });

    test('matches the un-fixed nearClip for a small/default body at a normal distance', () {
      final camera = OrbitCamera();
      // Default state: nearClip = 0.1, distance = 80 -> 80/20000 = 0.004,
      // already tighter than 0.1, so effectiveNearClip differs even here -
      // by design (see the getter's own doc comment: this can only ever
      // tighten, never loosen, relative to the old plain nearClip).
      expect(camera.effectiveNearClip, lessThanOrEqualTo(camera.nearClip));
    });

    test(
        'bug fix (bug report: "near clip plane... should be much more generous by default"): the '
        'near/far ratio was doubled (10000 -> 20000), halving effectiveNearClip for the same farClip/'
        'distance, so real geometry has to get twice as close to the camera before it clips, at any '
        'orbit angle', () {
      final camera = OrbitCamera()..setZoomBoundsForRadius(1000);
      camera.distance = camera.maxDistance; // stays inside the sceneRadius-based tightening branch
      // farClip = 22000 (see the "large body" setZoomBoundsForRadius test) ->
      // nearClip = farClip / 20000 = 1.1, half of what a 1:10000 ratio would
      // have given (2.2).
      expect(camera.nearClip, closeTo(1.1, 1e-9));
    });
  });

  test('reset returns to the default orbit state', () {
    final camera = OrbitCamera();
    final defaultPosition = camera.cameraFor(size).position.clone();

    camera.orbitByScreenDelta(50, 30);
    camera.panByScreenDelta(10, 10);
    camera.zoomByFactor(2.0);

    camera.reset();

    expect(camera.cameraFor(size).position, defaultPosition);
    expect(camera.distance, 80);
    expect(camera.target, vm.Vector3.zero());
  });

  test(
      'reset also restores the default fovRadiansY/halfHeight (Item 6) - "Reset view" must undo a '
      'scroll-zoomed lens, not just orientation/distance/target', () {
    final camera = OrbitCamera();
    final defaultFov = camera.fovRadiansY;
    final defaultHalfHeight = camera.halfHeight;

    camera.zoomFovTowardScreenPoint(0.5, const Offset(50, 40), size);
    camera.zoomHalfHeightTowardScreenPoint(0.5, const Offset(50, 40), size);
    expect(camera.fovRadiansY, isNot(defaultFov));
    expect(camera.halfHeight, isNot(defaultHalfHeight));

    camera.reset();

    expect(camera.fovRadiansY, closeTo(defaultFov, 1e-9));
    expect(camera.halfHeight, closeTo(defaultHalfHeight, 1e-9));
  });

  test('setTarget re-centers the camera and becomes what reset returns to', () {
    // The placeholder box's bounding-box centre isn't the world origin (see
    // boundsOfMesh), so once it's known, "Reset view" must snap back to it
    // rather than to (0,0,0).
    final camera = OrbitCamera();
    final centroid = vm.Vector3(5, 5, 5);

    camera.setTarget(centroid);
    expect(camera.target, centroid);

    camera.orbitByScreenDelta(50, 30);
    camera.panByScreenDelta(10, 10);
    camera.zoomByFactor(2.0);
    camera.reset();

    expect(camera.target, centroid);
  });

  test('reset clamps the default distance into a body-scaled zoom range smaller than it', () {
    // A small body's setZoomBoundsForRadius-derived maxDistance can sit
    // below the fixed default distance (80) reset would otherwise assign -
    // reset must respect the current bounds rather than escape them.
    final camera = OrbitCamera();
    camera.setZoomBoundsForRadius(1); // maxDistance = 20, below the default distance of 80.
    camera.zoomByFactor(0.5);

    camera.reset();

    expect(camera.distance, camera.maxDistance);
  });

  group('frameRadius (on-device feedback: Reset View too close for a large imported body)', () {
    test('a larger radius requires a larger distance to stay framed', () {
      final camera = OrbitCamera()..setZoomBoundsForRadius(1000);
      camera.frameRadius(10, size);
      final smallDistance = camera.distance;
      camera.frameRadius(100, size);
      final largeDistance = camera.distance;

      expect(largeDistance, greaterThan(smallDistance));
    });

    test('a landscape viewport is height-limited: matches the vertical-FOV-only formula', () {
      final camera = OrbitCamera()..setZoomBoundsForRadius(1000);
      const landscape = Size(400, 100); // aspectRatio 4, comfortably >= 1.
      camera.frameRadius(50, landscape);

      const halfFovY = 45 * 3.141592653589793 / 180 / 2;
      final expected = 50 * 1.2 / (0.4142135623730951 /* tan(halfFovY) */);
      expect(camera.distance, closeTo(expected, 1e-6));
      // Sanity-check the hand-computed tan constant above against dart:math.
      expect(0.4142135623730951, closeTo(math.tan(halfFovY), 1e-9));
    });

    test('a portrait viewport is width-limited: needs more distance than landscape for the same radius', () {
      final camera = OrbitCamera()..setZoomBoundsForRadius(1000);
      const portrait = Size(100, 400); // aspectRatio 0.25.
      const landscape = Size(400, 100);

      camera.frameRadius(50, portrait);
      final portraitDistance = camera.distance;
      camera.frameRadius(50, landscape);
      final landscapeDistance = camera.distance;

      expect(portraitDistance, greaterThan(landscapeDistance));
    });

    test('clamps into the current min/max zoom bounds rather than escaping them', () {
      final camera = OrbitCamera()..setZoomBoundsForRadius(1); // maxDistance = 20.
      camera.frameRadius(1000, size); // Would otherwise demand a huge distance.
      expect(camera.distance, camera.maxDistance);
    });

    test('non-positive radius or empty viewport size is a no-op', () {
      final camera = OrbitCamera();
      final original = camera.distance;
      camera.frameRadius(0, size);
      expect(camera.distance, original);
      camera.frameRadius(-5, size);
      expect(camera.distance, original);
      camera.frameRadius(50, Size.zero);
      expect(camera.distance, original);
    });
  });

  group('orbitAboutPointByScreenDelta (desktop input D2)', () {
    // The pivot's coordinates in the camera's own frame: unchanged means it
    // stays put on screen while the view turns about it.
    List<double> inCameraFrame(OrbitCamera camera, vm.Vector3 p) {
      final rel = p - camera.position;
      final back = (camera.position - camera.target).normalized();
      return [rel.dot(camera.right), rel.dot(camera.up), rel.dot(back)];
    }

    test('the pivot stays fixed in view while the camera turns', () {
      final camera = OrbitCamera()
        ..target = vm.Vector3(0, 0, 0)
        ..distance = 100;
      final pivot = vm.Vector3(20, -5, 10);
      final before = inCameraFrame(camera, pivot);
      final orientationBefore = camera.orientation.clone();

      camera.orbitAboutPointByScreenDelta(40, -25, pivot);

      final after = inCameraFrame(camera, pivot);
      for (var i = 0; i < 3; i++) {
        expect(after[i], closeTo(before[i], 1e-3)); // vector_math is float32
      }
      expect(camera.orientation != orientationBefore, isTrue, reason: 'it still orbits');
      expect(camera.distance, 100);
    });

    test('turns exactly as orbitByScreenDelta does; a pivot at the target changes nothing else', () {
      final plain = OrbitCamera()..target = vm.Vector3(1, 2, 3);
      final pivoted = OrbitCamera()..target = vm.Vector3(1, 2, 3);
      plain.orbitByScreenDelta(30, 10);
      pivoted.orbitAboutPointByScreenDelta(30, 10, vm.Vector3(1, 2, 3));
      expect(pivoted.orientation.x, closeTo(plain.orientation.x, 1e-6));
      expect(pivoted.orientation.w, closeTo(plain.orientation.w, 1e-6));
      expect((pivoted.target - plain.target).length, closeTo(0, 1e-4));
    });
  });

  // Device checks (3 Dec): a mouse pan keeps the model under the cursor. The world point under a screen point, on the plane through the
  // target facing the camera, is still under that screen point moved by the drag.
  for (final perspective in [true, false]) {
    test('panByScreenDeltaUnderCursor keeps the point under the cursor (${perspective ? 'perspective' : 'orthographic'})', () {
      const viewport = Size(1280, 720);
      final camera = OrbitCamera()
        ..isPerspective = perspective
        ..orbitByScreenDelta(37, -21);
      vm.Vector3 underCursor(Offset at) {
        final ray = camera.cameraFor(viewport).screenPointToRay(at, viewport);
        final normal = (camera.position - camera.target).normalized();
        final dir = ray.direction.normalized();
        final t = (camera.target - ray.origin).dot(normal) / dir.dot(normal);
        return ray.origin + dir * t;
      }

      const start = Offset(900, 250);
      const drag = Offset(-140, 95);
      final before = underCursor(start);
      final distanceBefore = camera.distance;
      camera.panByScreenDeltaUnderCursor(drag.dx, drag.dy, viewport.height);
      final after = underCursor(start + drag);
      // Within one pixel's width at the target's depth (the float32 unprojection is noisy to about a third of one; the old fixed rate missed
      // by over a hundred here).
      final onePixel = perspective ? 2 * camera.distance * math.tan(camera.fovRadiansY / 2) / viewport.height : 2 * camera.halfHeight / viewport.height;
      expect((after - before).length, lessThan(onePixel), reason: 'moved from $before to $after');
      expect(camera.distance, distanceBefore);
    });
  }

  test('panByScreenDeltaUnderCursor with no viewport height falls back to the touch rate', () {
    final a = OrbitCamera()..panByScreenDelta(10, 5);
    final b = OrbitCamera()..panByScreenDeltaUnderCursor(10, 5, 0);
    expect(b.target, a.target);
  });
}

