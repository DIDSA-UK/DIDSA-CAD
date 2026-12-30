import 'dart:math' as math;
import 'dart:ui' show Offset, Size;

import 'package:flutter_scene/scene.dart' hide OrthographicCamera, OrthographicProjection;
import 'package:vector_math/vector_math.dart' as vm;

import 'orthographic_camera.dart';
import 'reference_planes.dart';
import 'sketch_geometry_3d.dart';

// A3: near/far clip defaults adjacent to where clip distances are set.
// kDefaultNearClip: 0.1 mm is the minimum without z-fighting on a 24-bit
// depth buffer. kDefaultFarClip: 3000 mm keeps parts up to ~1000 mm visible
// from any orbit angle (the auto-fit on recentre can extend this further).
const double kDefaultNearClip = 0.1;
const double kDefaultFarClip = 3000.0;

/// Mutable orbit/pan/zoom state for the 3D viewport - the 3D equivalent of
/// [SketchViewport], producing a `flutter_scene` [PerspectiveCamera] for a
/// given canvas size.
///
/// Orientation is tracked as a quaternion rather than azimuth/elevation
/// Euler angles. An earlier azimuth/elevation version had to clamp
/// elevation just shy of the poles, because at the poles azimuth becomes
/// meaningless and the look-at-style camera construction flips - in
/// practice this felt like the camera "getting stuck" and refusing to
/// rotate past certain orientations. Composing incremental rotations as
/// quaternions has no such pole: [direction] and [up] are both derived from
/// the same [orientation] and stay mutually consistent (orthogonal) at any
/// orientation, including looking straight down or straight up, so orbiting
/// can pass through them smoothly with no dead zone or flip.
class OrbitCamera {
  /// Zoom bounds used when no body exists yet (or the current body is
  /// empty) to scale them against - see [setZoomBoundsForRadius].
  static const double defaultMinDistance = 5;
  static const double defaultMaxDistance = 300;

  /// Multiplier applied to a body's bounding-sphere radius to derive
  /// [maxDistance] - chosen so it keeps the camera close enough to still be
  /// a recognisable shape on screen (radius x20), per the brief's own
  /// heuristic. [minDistance] is no longer radius-derived directly - see
  /// [nearClip]/[setZoomBoundsForRadius].
  static const double _maxDistanceRadiusFactor = 20;

  /// [nearClip]/[farClip] defaults - used whenever no body exists yet (or
  /// the current body is empty). Alias the top-level [kDefaultNearClip]/
  /// [kDefaultFarClip] so callers that already use the class-level names
  /// keep working without changes.
  static const double defaultNearClip = kDefaultNearClip;
  static const double defaultFarClip = kDefaultFarClip;

  /// Multiplier applied to a body's bounding-sphere radius to derive
  /// [farClip].
  ///
  /// Bug fix (on-device feedback: "at a certain level of zoom, the geometry
  /// and shading becomes invisible - it should always be visible"): this
  /// was a flat `4.0`, independent of [_maxDistanceRadiusFactor] (`20`) -
  /// once a radius grew past [_minFarClip]'s own floor (so [farClip]
  /// actually followed this factor instead of sitting at the floor), the
  /// camera's own allowed zoom-out range (up to `radius *
  /// _maxDistanceRadiusFactor`) reached 5x farther than the far clip plane
  /// (`radius * 4.0`) - the outer 80% of the allowed zoom-out range put
  /// [target] (and everything near it, i.e. the actual geometry) beyond
  /// [farClip], clipped from every angle. Kept `>= _maxDistanceRadiusFactor`
  /// plus a whole extra `radius` of margin (the target's own bounding
  /// sphere can extend a further `radius` past target itself, in the worst
  /// case looking straight along the sphere's own diameter) - both
  /// expressed as one invariant here, rather than two independent constants
  /// that can drift apart the same way again.
  static const double _farClipRadiusFactor = _maxDistanceRadiusFactor + 2;

  /// [farClip] never drops below this, even for a tiny/empty body - keeps
  /// the fixed reference planes (which extend well beyond any one body)
  /// from being clipped. Matches [kDefaultFarClip] so a model always sees
  /// the same minimum depth budget.
  static const double _minFarClip = kDefaultFarClip;

  /// [nearClip] is derived as `farClip / _nearFarRatio`.
  ///
  /// Bug fix (bug report: "when orbiting a part, it gets clipped... not
  /// affected by zoom... recentre fixes it... looks like a near clip
  /// plane, should be much more generous by default"): most instances of
  /// this were actually [OrbitCamera.target] going stale relative to real
  /// geometry (see [PartViewportState.reframeCameraIfStillFollowing]'s own
  /// fix for that root cause) - but as defense-in-depth, and per the
  /// explicit ask for a more generous default, this was doubled from
  /// `10000.0` to `20000.0`, halving [nearClip]/[effectiveNearClip] for the
  /// same [farClip]/[distance] so real geometry has to get twice as close to
  /// the camera before the near plane starts clipping it, at any orbit
  /// angle. Still safe for a 24-bit depth buffer (a 1:20000 near/far ratio
  /// is well within what 24 bits of depth precision comfortably resolves;
  /// z-fighting risk only becomes real several orders of magnitude further
  /// out than this).
  static const double _nearFarRatio = 20000.0;

  /// [minDistance] is derived as `nearClip * _minDistanceNearClipFactor` -
  /// keeps the camera just outside the near clip plane, so zooming in is
  /// limited by the depth buffer's precision, not an arbitrary distance
  /// that doesn't scale with the scene (see Item 2 of the Stage 16 brief).
  static const double _minDistanceNearClipFactor = 2.0;

  /// Mutable, unlike the fixed bounds of an earlier version - scaled to the
  /// accumulated mesh's actual size by [setZoomBoundsForRadius] (see
  /// [PartViewport._syncMeshNode]) so zooming out always stops a sensible
  /// distance from the current geometry rather than a one-size-fits-all
  /// fixed distance.
  double minDistance = defaultMinDistance;
  double maxDistance = defaultMaxDistance;

  /// Camera frustum near/far clip distances, fed into [cameraFor]'s
  /// [PerspectiveCamera] as `fovNear`/`fovFar` - scaled to the current body's
  /// bounding-sphere radius by [setZoomBoundsForRadius], the same hook
  /// [minDistance]/[maxDistance] use, so a large model is never far-clipped
  /// and the near clip plane (and so [minDistance]) shrinks to match a small
  /// one.
  double nearClip = defaultNearClip;
  double farClip = defaultFarClip;

  /// A hard floor under [effectiveNearClip] purely to keep the near plane
  /// from ever reaching exactly zero (or negative) as [distance] shrinks
  /// towards it - well below any real machining/CAD feature size, so it
  /// never itself becomes the limiting factor for how close a user can
  /// meaningfully zoom.
  static const double _minAbsoluteNearClip = 1e-4;

  /// Bug fix (on-device feedback: "when zooming very close to a body and
  /// the body gets too close to the camera, the body gets clipped... in
  /// CAD software this is not normal behaviour and the engineer may want
  /// to inspect very small details"): [nearClip] above is a *static* value,
  /// scaled once from the whole body's own bounding-sphere radius by
  /// [setZoomBoundsForRadius] - it has no idea how close the *camera*
  /// currently is, only how big the *body* is. On any body larger than
  /// roughly a metre this leaves the near plane sitting a millimetre or
  /// more out even once [distance] itself has been zoomed in much closer
  /// than that (confirmed by the numbers: [minDistance] is derived from
  /// the *same* [nearClip], so the zoom-in limit already allows getting
  /// far closer than [nearClip] itself ever shrinks to on its own) - a
  /// small local feature (a fillet, a thin wall) within that fixed
  /// distance of the camera gets clipped, with no way to get closer to
  /// inspect it, regardless of how far in the user has already zoomed.
  ///
  /// This is what [cameraFor] actually feeds the renderer instead of the
  /// raw [nearClip] field: whichever is *smaller* of [nearClip] itself and
  /// `clipDistance / _nearFarRatio` - the same safe 1:10000 ratio [nearClip]
  /// is already derived with, just recomputed continuously against the
  /// camera's own current distance rather than frozen at whatever
  /// [setZoomBoundsForRadius] last saw. Taking the smaller of the two
  /// (never the larger) means this can only ever *tighten* the near plane
  /// relative to today's behaviour, never loosen it - so a normal,
  /// zoomed-out view is completely unaffected, and only genuinely close-up
  /// zooming benefits. [farClip] is deliberately left untouched: it
  /// already has its own manual-override escape hatch
  /// ([PartViewport.farClip]/[PartViewport.onFarClipChanged]), and letting
  /// distant geometry drop out of view once the user has zoomed in
  /// extremely close on one small feature is the same trade-off every
  /// mainstream CAD tool makes (a fixed-precision depth buffer cannot
  /// simultaneously resolve sub-millimetre detail up close *and* keep a
  /// multi-metre assembly in the same depth range without z-fighting) -
  /// this only ever narrows the *near* side of that window.
  ///
  /// Bug fix (on-device feedback, follow-up to the above: panning so
  /// [target] sits away from the actual feature the camera is nose-up
  /// against still clipped that feature, even zoomed in close, because
  /// [distance] alone is camera-to-*target*, not camera-to-the-geometry-
  /// that's-actually-close): `clipDistance` also considers the camera's
  /// distance to the nearest point of the whole scene's own bounding
  /// sphere ([sceneCenter]/[sceneRadius], set by [setZoomBoundsForRadius]
  /// alongside [nearClip]/[farClip]), tightening further whenever that's
  /// smaller than [distance].
  ///
  /// Only applied while the camera is provably *outside* that bounding
  /// sphere (`distanceToCenter > sceneRadius`) - a camera *inside* the
  /// sphere (the common case: [target] at or near the sphere's own centre,
  /// [distance] well under [sceneRadius] while zoomed into one small
  /// feature) tells you nothing about how close any real surface actually
  /// is, since the sphere only bounds where geometry *might* be, not where
  /// it definitely isn't - forcing a tighter clip there would wrongly
  /// clamp [effectiveNearClip] to its absolute floor on every ordinary
  /// zoomed-in view, not just the panned-away-from-target case this is
  /// meant to catch. Outside the sphere, though, `distanceToCenter -
  /// sceneRadius` *is* a true lower bound on distance to any point the
  /// geometry could occupy - exactly the case of the camera approaching a
  /// body's outer surface away from [target] (e.g. after panning), which
  /// is what this targets.
  double get effectiveNearClip {
    var clipDistance = distance;
    if (sceneRadius > 0) {
      final distanceToCenter = (position - sceneCenter).length;
      if (distanceToCenter > sceneRadius) {
        clipDistance = math.min(clipDistance, distanceToCenter - sceneRadius);
      }
    }
    return math.max(math.min(nearClip, clipDistance / _nearFarRatio), _minAbsoluteNearClip);
  }

  /// [farClip], widened - never narrowed - so the far plane always reaches the far side of the scene's bounding
  /// sphere from the camera's CURRENT position. The stored [farClip] is a radius-derived constant (or the user's View
  /// menu override); neither knows where the camera is, so a camera framed from further out than the constant assumed
  /// (a portrait phone, a long part, an assembly) clipped geometry that was plainly in view.
  double get effectiveFarClip {
    if (sceneRadius <= 0) return farClip;
    return math.max(farClip, ((position - sceneCenter).length + sceneRadius) * 1.1);
  }

  /// The whole scene's own bounding-sphere center/radius, set by
  /// [setZoomBoundsForRadius] alongside [nearClip]/[farClip] - see
  /// [effectiveNearClip]'s own doc comment for why this is tracked
  /// separately from [target] (which the user can pan away from the actual
  /// geometry).
  vm.Vector3 sceneCenter = vm.Vector3.zero();
  double sceneRadius = 0;

  /// Radians/pixel for a mouse drag or 1:1-scaled touch drag - matches the
  /// "real device px -> visible angle" feel [SketchViewport] aims for with
  /// its own per-pixel sensitivity constants.
  static const double orbitSensitivity = 0.01;

  /// World units of [target] travel per screen pixel of pan drag, *
  /// [_effectiveDistanceForPanSensitivity] - panning by a fixed angle/world-
  /// distance per pixel would feel too fast when zoomed in and too slow
  /// zoomed out, so it scales with how far the camera currently *appears*
  /// to be from its target (see that getter's own doc comment for why,
  /// post-Item-6, that's no longer simply [distance]).
  static const double panSensitivityPerDistance = 0.002;

  /// Bug fix (on-device feedback, immediately following Item 6: "pan feels
  /// hyper sensitive"): [panByScreenDelta] used to scale directly by
  /// [distance] - correct back when zooming in/out always shrank/grew
  /// [distance] itself (the old dolly zoom), so pan sensitivity naturally
  /// shrank right along with the zoomed-in view. Item 6 moved interactive
  /// zoom onto [fovRadiansY]/[halfHeight] instead, deliberately leaving
  /// [distance] to only change via [reset]/[frameRadius] - so at any zoom
  /// level reached by scrolling, [distance] now sits at whatever it was
  /// last framed to, completely unrelated to how zoomed-in the view
  /// currently looks. Panning by raw [distance] then moves the same
  /// absolute world distance per pixel regardless of zoom level, while the
  /// *visible* extent shrinks as [fovRadiansY]/[halfHeight] narrow - so a
  /// pixel of drag covers an ever-larger fraction of the actually-visible
  /// frame the more zoomed in the view is, exactly the "too fast zoomed in"
  /// feel [panSensitivityPerDistance]'s own doc comment already knew to
  /// avoid, just reintroduced from the zoom side instead of the pan side.
  ///
  /// This restores the old *feel* by computing the same effective-distance
  /// [panByScreenDelta] would have seen under the old, always-in-sync
  /// dolly zoom: the current visible half-height at [target]'s own depth,
  /// converted back into a "distance" via the inverse of
  /// [_halfHeightForDistance] - i.e. exactly [distance] itself whenever
  /// [fovRadiansY]/[halfHeight] sit at their own defaults (both formulas
  /// collapse to the identity there - confirmed algebraically, not just by
  /// spot-check), shrinking/growing proportionally as the user scroll-zooms
  /// away from that default, same as [distance] itself always used to.
  double get _effectiveDistanceForPanSensitivity =>
      isPerspective ? distance * math.tan(fovRadiansY / 2) / math.tan(_defaultFovRadiansY / 2) : halfHeight / math.tan(_defaultFovRadiansY / 2);

  // A4/Phase 2: perspective vs orthographic toggle, wired through the View
  // menu. Was a dead flag until the sketcher restructure's Phase 2 - real
  // orthographic rendering needed flutter_scene to expose a usable
  // CameraProjection extension point, confirmed possible (and needed) by
  // Spike B - see [cameraFor] for where this now actually takes effect.
  bool isPerspective = false;

  static final vm.Vector3 _localRight = vm.Vector3(1, 0, 0);
  static final vm.Vector3 _localUp = vm.Vector3(0, 1, 0);
  static final vm.Vector3 _localBack = vm.Vector3(0, 0, 1);

  /// Rotation from the local camera frame (right=+X, up=+Y, the camera sits
  /// along +Z looking back towards [target]) into world space. [direction],
  /// [up] and [right] are all read from this rather than stored separately,
  /// so they can never drift out of being mutually orthogonal.
  vm.Quaternion orientation;
  double distance;
  vm.Vector3 target;

  /// Item 6 (on-device feedback, repeated across several rounds: zooming in
  /// on a Body's corner kept losing it "far too soon" - traced every time
  /// back to [zoomByFactor]/[zoomTowardScreenPoint] changing [distance], i.e.
  /// dollying the camera physically through the scene rather than zooming
  /// its lens. A prior fix ([zoomTowardScreenPoint]) only anchored *which*
  /// point the dolly moved toward (the cursor instead of always [target]) -
  /// it never stopped being a dolly, so any off-axis point (a corner is the
  /// common case) still swept toward the frame edge under ordinary
  /// perspective foreshortening as [distance] shrank. A true "lens zoom"
  /// (the part visibly grows while the camera itself stays put) has to
  /// change the field of view instead - [fovRadiansY] is that live zoom
  /// state under [isPerspective] ([halfHeight] below is its orthographic
  /// counterpart), read directly by [cameraFor]/[orthographicCameraFor]
  /// rather than [distance]-derived the way both used to be. [distance] now
  /// only changes via [reset]/[frameRadius] (initial framing, not zoom) -
  /// see [zoomFovTowardScreenPoint]/[zoomHalfHeightTowardScreenPoint], the
  /// scroll-wheel zoom's new call targets ([PartViewportState.
  /// _handlePointerSignal]), for the actual zoom math.
  double fovRadiansY = _defaultFovRadiansY;

  /// [halfHeight]'s orthographic counterpart to [fovRadiansY] - see that
  /// field's own doc comment. World-space half-height of the orthographic
  /// view volume, read directly by [orthographicCameraFor] instead of being
  /// derived from [distance] on every call the way it used to be.
  double halfHeight = _halfHeightForDistance(_defaultDistance);

  /// [fovRadiansY]'s zoom-in/zoom-out bounds - mirrors [minDistance]/
  /// [maxDistance]'s own role, just for the FOV-based zoom [fovRadiansY]
  /// now drives instead. Scaled to the current body by
  /// [setZoomBoundsForRadius], same as [minDistance]/[maxDistance] are.
  double minFovRadiansY = _fovForHalfHeight(_halfHeightForDistance(defaultMinDistance), _defaultDistance);
  double maxFovRadiansY = _fovForHalfHeight(_halfHeightForDistance(defaultMaxDistance), _defaultDistance);

  /// [halfHeight]'s own zoom-in/zoom-out bounds - the orthographic
  /// counterpart to [minFovRadiansY]/[maxFovRadiansY], expressed directly in
  /// world units since [halfHeight] (unlike [fovRadiansY]) has no [distance]
  /// dependency to convert through.
  double minHalfHeight = _halfHeightForDistance(defaultMinDistance);
  double maxHalfHeight = _halfHeightForDistance(defaultMaxDistance);

  /// flutter_scene's own default vertical FOV (45 degrees) - what
  /// [fovRadiansY]/[halfHeight] both start at, and what [reset] returns them
  /// to, matching the fixed FOV every zoom-distance tuning in this file
  /// (`_maxDistanceRadiusFactor`, [frameRadius], [orthographicCameraFor])
  /// already assumes.
  static const double _defaultFovRadiansY = math.pi / 4;

  /// The world-space visible half-height at [distance] under
  /// [_defaultFovRadiansY] - the shared "how big a world-space extent does
  /// the old distance-based zoom range correspond to" conversion
  /// [setZoomBoundsForRadius] and the field initializers above both use, so
  /// the new FOV-based zoom covers the same effective range the old
  /// distance-based dolly zoom did.
  static double _halfHeightForDistance(double distance) => distance * math.tan(_defaultFovRadiansY / 2);

  /// The inverse conversion - [_halfHeightForDistance] genuinely inverted
  /// via `2 * atan(halfHeight / distance)` (see this class's own Item 6
  /// design note on [fovRadiansY]), not merely an approximation: this is
  /// exactly the vertical-FOV angle a [halfHeight]-tall view volume subtends
  /// at [distance].
  static double _fovForHalfHeight(double halfHeight, double distance) => 2 * math.atan(halfHeight / distance);

  /// What [reset] returns [distance] to, clamped to the current
  /// [minDistance]/[maxDistance] - those bounds may since have been
  /// narrowed by [setZoomBoundsForRadius] to a body smaller than this
  /// default, so resetting can't just assign it outright.
  ///
  /// Stage 19a Item 6: was `30`, which - given `flutter_scene`'s 45-degree
  /// default vertical FOV and the fixed reference planes' real
  /// [referencePlaneSize] of 20 world units - left the planes filling
  /// nearly the full screen (~80% of its linear extent) on a cold launch.
  /// Raised to `48` (planes ~25% of screen, ~50% of linear extent) to fix
  /// that, then further out to `80` by explicit request to push the
  /// default zoom level farther out still (planes now read at roughly
  /// (48/80)^2 ≈ 36% of that screen coverage - correspondingly smaller/
  /// farther-looking on open). Also what "Reset View" (see [reset])
  /// returns to, whenever the loaded body's zoom-out bound allows it -
  /// a small body's own `maxDistance` (see [setZoomBoundsForRadius])
  /// still clamps below this exactly as it did before, unaffected by this
  /// constant's value.
  static const double _defaultDistance = 80;

  /// What [reset] returns [target] to - defaults to the origin, but
  /// [setTarget] moves this along with [target] so "Reset view" re-centers
  /// on the real geometry instead of snapping back to world-space (0,0,0).
  vm.Vector3 _defaultTarget;

  OrbitCamera({this.distance = _defaultDistance, vm.Vector3? target})
      : target = target ?? vm.Vector3.zero(),
        _defaultTarget = target ?? vm.Vector3.zero(),
        orientation = _defaultOrientation();

  /// **2026-07-22, re-calibrated against the now-fixed renderer**: a fresh
  /// on-device reading from the (now-trusted, post-[FixedPerspectiveCamera])
  /// debug camera-orientation overlay -
  /// ```
  /// X: right=0.71 up=-0.41 out=0.58
  /// Y: right=-0.00 up=0.82 out=0.58
  /// Z: right=-0.71 up=-0.41 out=0.58
  /// ```
  /// - read directly as [right]=`(0.71, -0.00, -0.71)` and
  /// [up]=`(-0.41, 0.82, -0.41)` (column i = world axis i's own `right`/`up`
  /// component), matched to the nearest exact unit vectors: `(1, 0, -1)` and
  /// `(-1, 2, -1)`, both normalized (`0.7071`/`0.4082`/`0.8165` all round to
  /// the captured `0.71`/`0.41`/`0.82`) - still a true-isometric-magnitude
  /// corner (the same `sqrt(2/3)` "tall" component the previous corner had,
  /// just on a different axis), confirmed orthonormal by construction
  /// (`right·up = 0`, both unit length) rather than assumed. `back` is
  /// still `right.cross(up)`, and this construction (see below) still
  /// satisfies `renderRight == right`/`renderUp == up` directly under
  /// [FixedPerspectiveCamera]'s corrected `forward.cross(up)` order - the
  /// exact same relationship the previous round's negation-derivation
  /// established, re-verified for this new pair of vectors rather than
  /// re-assumed (`(1,0,-1).cross((-1,2,-1)) = (2, 2, 2)`, i.e. `forward =
  /// -back` comes out proportional to `(-1,-1,-1)`, matching the captured
  /// `out=(0.58, 0.58, 0.58)` reading exactly).
  static vm.Quaternion _isometricOrientation() {
    final right = vm.Vector3(1, 0, -1).normalized();
    final up = vm.Vector3(-1, 2, -1).normalized();
    final back = right.cross(up);
    // vector_math's own Quaternion.rotate() computes `conjugate(this) * v *
    // this`, not the more commonly assumed `this * v * conjugate(this)` -
    // .conjugated() compensates so `.rotated(localAxis)` actually produces
    // right/up/back as constructed above, not their own inverse rotation
    // (confirmed empirically, not assumed - see the git history of this
    // file's own previous round for the numeric probe that found it).
    return vm.Quaternion.fromRotation(vm.Matrix3.columns(right, up, back)).conjugated();
  }

  /// The default cold-start view - now the same true isometric corner as
  /// [isometricOrientation] (see [_isometricOrientation]'s own doc comment)
  /// rather than a separate, looser ~30-degree elevation - on-device feedback
  /// specifically asked for "the nearest isometric view" as the default.
  static vm.Quaternion _defaultOrientation() => _isometricOrientation();

  /// The standard CAD isometric corner view, plane-independent unlike
  /// [orientationFacingPlane] - used for the sketch-orientation-definition
  /// step, before the user has confirmed which plane/flip/rotation they're
  /// actually defining, so there's no single "facing" view yet to animate
  /// the camera toward. Now identical to [_defaultOrientation] (see its own
  /// doc comment) - both are "the" isometric view, not two different ones.
  static vm.Quaternion isometricOrientation() => _isometricOrientation();

  /// Scenes (`docs/scenes-scope.md`): the orientation that looks from [eye] towards [target] with [up] as near to up as
  /// it can be - [_isometricOrientation]'s construction (right, up, back columns) from a look direction.
  static vm.Quaternion orientationLookingFrom(vm.Vector3 eye, vm.Vector3 target, vm.Vector3 up) {
    final back = (eye - target).normalized();
    var right = up.cross(back);
    if (right.length < 1e-9) right = vm.Vector3(1, 0, 0).cross(back).length > 1e-9 ? vm.Vector3(1, 0, 0).cross(back) : vm.Vector3(0, 1, 0).cross(back);
    right.normalize();
    final trueUp = back.cross(right)..normalize();
    return vm.Quaternion.fromRotation(vm.Matrix3.columns(right, trueUp, back)).conjugated();
  }

  /// Unit vector from [target] towards the camera.
  vm.Vector3 get _direction => orientation.rotated(_localBack);

  vm.Vector3 get _up => orientation.rotated(_localUp);

  vm.Vector3 get _right => orientation.rotated(_localRight);

  /// Public accessors for the camera's local axes — used by
  /// `PartViewportState._worldToScreen` for box-selection projection (A2).
  vm.Vector3 get up => _up;
  vm.Vector3 get right => _right;

  /// World-space camera position derived from [target]/[orientation]/
  /// [distance] - the same value [cameraFor] feeds [PerspectiveCamera].
  vm.Vector3 get position => target + _direction * distance;

  /// World units per logical pixel for what is at [point], in a viewport [viewportHeight] pixels high; null when that is behind the camera.
  double? worldPerPixelAt(vm.Vector3 point, double viewportHeight) {
    if (!(viewportHeight > 0)) return null;
    if (!isPerspective) return 2 * halfHeight / viewportHeight;
    final depth = distance - (point - target).dot(_direction);
    return depth <= 0 ? null : 2 * depth * math.tan(fovRadiansY / 2) / viewportHeight;
  }

  /// Where the default planes are drawn: the Origin of the Part being worked on. Null when none is.
  vm.Vector3? referencePlanesAt;

  /// Half the side, in world units, that the default planes at [at] have now: a constant size on the screen. Null behind the camera.
  double? referencePlaneHalfSizeAt(vm.Vector3 at, Size viewportSize) {
    final perPixel = worldPerPixelAt(at, viewportSize.height);
    return perPixel == null ? null : perPixel * referencePlaneHalfSizePx(viewportSize);
  }

  /// The corners of the made planes that are drawn: a plane may be larger than the model, or far from it, and is not to be cut off.
  List<vm.Vector3> madePlaneCorners = const [];

  /// How far in front of the camera the default planes and the made ones begin and end, for the depth range. Null when there are none.
  (double, double)? _planeReach(Size viewportSize) {
    var reach = _referencePlaneReach(viewportSize);
    for (final corner in madePlaneCorners) {
      final depth = distance - (corner - target).dot(_direction);
      final slack = 1 + depth.abs() * 0.01;
      reach = (math.min(reach?.$1 ?? depth, depth) - slack, math.max(reach?.$2 ?? depth, depth) + slack);
    }
    return reach;
  }

  /// How far in front of the camera the default planes begin and end, for the depth range: zoomed far out they reach past the model.
  (double, double)? _referencePlaneReach(Size viewportSize) {
    final at = referencePlanesAt, half = at == null ? null : referencePlaneHalfSizeAt(at, viewportSize);
    if (at == null || half == null) return null;
    final depth = distance - (at - target).dot(_direction), corner = half * math.sqrt2 * 1.05;
    return (depth - corner, depth + corner);
  }

  /// Returns a [PerspectiveCamera] or [OrthographicCamera] depending on
  /// [isPerspective] - the two are interchangeable to every caller
  /// (`screenPointToRay`/`getViewTransform`/`getFrustum`/`scene.render` are
  /// all implemented once on the base `Camera` class), so this is the one
  /// place that decision gets made.
  Camera cameraFor(Size size) {
    final planes = _planeReach(size);
    if (isPerspective) {
      // FixedPerspectiveCamera, not flutter_scene's own PerspectiveCamera -
      // see orthographic_camera.dart's correctedLookAt for why: that
      // package's own view-matrix construction is a confirmed, genuine
      // mirror (2026-07-22), not this class.
      return FixedPerspectiveCamera(
        position: position,
        target: target,
        up: _up,
        fovRadiansY: fovRadiansY,
        fovNear: effectiveNearClip,
        fovFar: planes == null ? effectiveFarClip : math.max(effectiveFarClip, planes.$2),
      );
    }
    return orthographicCameraFor(this, size, alsoShow: planes);
  }

  /// Drag-to-orbit: real-device testing found all four drag directions felt
  /// backwards under the original `-dyPixels`/`-dxPixels` mapping, so both
  /// signs were flipped to `+dyPixels`/`+dxPixels`. That fixed vertical
  /// (pitch) orbit, but horizontal (yaw) orbit was still backwards -
  /// swiping left rotated the model right and vice versa - so only the yaw
  /// term was flipped again, back to `-dxPixels`; the pitch term's
  /// `+dyPixels` untouched and confirmed correct on-device. Pitch is
  /// applied about the camera's *current* right axis, and yaw about the
  /// camera's *current* up axis - both read fresh from [orientation] every
  /// call, so each always tilts/swings the view the way it's currently
  /// facing, regardless of how far it's already been orbited.
  ///
  /// An earlier version yawed about the *fixed* world-up axis instead, with
  /// a special-cased sign flip once [_up] pointed away from world-up (i.e.
  /// past vertical, where the model reads as "upside-down") to keep
  /// horizontal drag direction feeling consistent. Yawing about the
  /// camera's own current up axis needs no such case: that axis already
  /// incorporates whatever pitch has been applied, so a horizontal drag
  /// always swings the view the same way relative to the camera's own
  /// point of view, at any orientation - this is the standard
  /// trackball-style orbit. Composed as quaternions, with no clamping, so
  /// this never gets stuck.
  ///
  /// **2026-07-22**: yaw's sign flipped back to `+dxPixels` (pitch
  /// untouched). This drag mapping was hand-tuned entirely by feel against
  /// [FixedPerspectiveCamera]'s predecessor - flutter_scene's own, now-fixed
  /// `PerspectiveCamera`, which had a confirmed left-right mirror baked into
  /// its view matrix (see `orthographic_camera.dart`'s `correctedLookAt`).
  /// [_right]/[_up]/[orientation]'s own math are all untouched by that fix
  /// (only how a given orientation actually renders on screen changed), so
  /// a horizontal swipe now visibly swings the model the opposite way it
  /// used to for the exact same [orientation] change - on-device feedback
  /// confirmed only horizontal orbit felt backwards post-fix, consistent
  /// with the render fix only mirroring the horizontal axis, vertical
  /// unaffected (see [FixedPerspectiveCamera]'s own doc comment).
  void orbitByScreenDelta(double dxPixels, double dyPixels) {
    final pitch = vm.Quaternion.axisAngle(_right, dyPixels * orbitSensitivity);
    final yaw = vm.Quaternion.axisAngle(_up, dxPixels * orbitSensitivity);
    orientation = (orientation * pitch * yaw).normalized();
  }

  /// Desktop input D2: [orbitByScreenDelta], but pivoting on [pivot] (the
  /// geometry under the cursor when a middle drag began - SOLIDWORKS'
  /// rotate-about-entity) instead of [target]: [target]'s offset from
  /// [pivot] is carried round in the camera's own frame, so [pivot] stays
  /// where it is on screen while the view turns about it.
  void orbitAboutPointByScreenDelta(double dxPixels, double dyPixels, vm.Vector3 pivot) {
    final offset = target - pivot;
    final alongRight = offset.dot(_right);
    final alongUp = offset.dot(_up);
    final alongBack = offset.dot(_direction);
    orbitByScreenDelta(dxPixels, dyPixels);
    target = pivot + _right * alongRight + _up * alongUp + _direction * alongBack;
  }

  /// Drag-to-pan: moves [target] (and so the whole view) in the camera's own
  /// screen-relative right/up plane, so the point under the cursor at drag
  /// start tracks the cursor - the same "grab and drag the scene" feel as
  /// [SketchViewport.panByScreenDelta], just projected into 3D.
  ///
  /// **2026-07-22**: horizontal term's sign flipped (`-_right`, was
  /// `+_right`; vertical `+_up` untouched) - the same class of fix as
  /// [orbitByScreenDelta]'s own (see its doc comment): `_right`/`_up` are
  /// [OrbitCamera]'s own local-frame getters, unrelated to and unchanged by
  /// [FixedPerspectiveCamera]'s render fix, so a two-finger pan that was
  /// hand-tuned by feel against the *old*, mirrored renderer now visibly
  /// drags the scene the opposite way horizontally for the same finger
  /// movement - on-device feedback confirmed only left/right felt backwards,
  /// consistent with the render fix only mirroring the horizontal axis.
  void panByScreenDelta(double dxPixels, double dyPixels) {
    final scale = panSensitivityPerDistance * _effectiveDistanceForPanSensitivity;
    target = target - _right * (dxPixels * scale) + _up * (dyPixels * scale);
  }

  /// A mouse pan (device checks, 3 Dec: "the model moves at a different speed to the mouse cursor"): the point under the cursor at [target]'s
  /// depth stays under it. [panByScreenDelta]'s fixed rate per pixel ignores the viewport's size, so on a DeX monitor the model ran about twice
  /// as fast as the cursor. One pixel here is `worldUnitsPerPixel`'s size (`edge_batching.dart`) at [target]'s depth for a viewport [viewportHeightPx] tall (the
  /// same measure the edge widths use). Touch pans keep [panByScreenDelta], tuned by feel. A viewport with no height falls back to it.
  void panByScreenDeltaUnderCursor(double dxPixels, double dyPixels, double viewportHeightPx) {
    if (!(viewportHeightPx > 0)) return panByScreenDelta(dxPixels, dyPixels);
    final scale = isPerspective ? 2 * distance * math.tan(fovRadiansY / 2) / viewportHeightPx : 2 * halfHeight / viewportHeightPx;
    target = target - _right * (dxPixels * scale) + _up * (dyPixels * scale);
  }

  void zoomByFactor(double scaleFactor) {
    distance = (distance * scaleFactor).clamp(minDistance, maxDistance);
  }

  /// Puts [middle] in the middle of a view [viewportHeight] pixels high, at [mmPerPixel] there, without turning.
  void lookAtMiddle(vm.Vector3 middle, double mmPerPixel, double viewportHeight) {
    target = middle;
    final half = mmPerPixel * viewportHeight / 2;
    if (isPerspective) {
      distance = (half / math.tan(fovRadiansY / 2)).clamp(minDistance, maxDistance);
    } else {
      halfHeight = half.clamp(minHalfHeight, maxHalfHeight);
      distance = (half / math.tan(_defaultFovRadiansY / 2)).clamp(minDistance, maxDistance);
    }
  }

  /// [zoomByFactor]'s cursor-anchored counterpart - scroll-wheel zoom's own
  /// call site ([PartViewportState._handlePointerSignal]) uses this instead.
  ///
  /// Bug fix (on-device feedback: zooming in on a Body's corner - hovering
  /// the cursor directly over it and scrolling - lost the corner from view
  /// "far too soon", well before the zoom itself would explain it; a
  /// zoomed-in screenshot sequence showed the corner sweeping toward a
  /// screen edge and being swallowed by whichever single face happened to
  /// sit nearest [target]'s own viewing axis, a handful of scroll ticks
  /// later): [zoomByFactor] only ever changes [distance], always dollying
  /// straight along the *existing* [target]-to-camera axis - it has no idea
  /// where on screen the user is even pointing. Zooming in on anything not
  /// already dead-centered on [target] (a corner near a Body's edge is the
  /// common case) sweeps that point toward the frame edge at an
  /// accelerating rate as [distance] shrinks (ordinary perspective
  /// foreshortening off-axis), while the face nearest the true viewing axis
  /// balloons to fill the screen - reads exactly like the corner "clipped
  /// out of view", though no clip plane is actually involved.
  ///
  /// [screenPoint]/[viewportSize] identify the same point every other
  /// screen-space hit-test in this file already resolves via
  /// [Camera.screenPointToRay] - [anchor] approximates the world point the
  /// user is pointing at by walking that ray out to the *current* [distance]
  /// (the same depth [target] itself already sits at) rather than
  /// raycasting the real mesh, cheap and good enough: this only has to bias
  /// [target] toward roughly the right neighbourhood, not land on the exact
  /// surface point, and the bias compounds correctly over repeated ticks
  /// either way. [target] is then nudged toward [anchor] by the same
  /// fraction [distance] just shrank by - zooming in slides [target] toward
  /// wherever the cursor is hovering (so that point grows under the cursor,
  /// staying on screen, instead of sliding off it), zooming out slides
  /// [target] away from it (the standard, symmetric "zoom out from cursor"
  /// counterpart) - a no-op, same as [zoomByFactor], once already at
  /// [minDistance]/[maxDistance] (`newDistance == distance` then, so `t`
  /// comes out exactly `0`).
  void zoomTowardScreenPoint(double scaleFactor, Offset screenPoint, Size viewportSize) {
    final newDistance = (distance * scaleFactor).clamp(minDistance, maxDistance);
    if (newDistance == distance) return;
    final ray = cameraFor(viewportSize).screenPointToRay(screenPoint, viewportSize);
    final rayDirection = ray.direction.normalized();
    final anchor = ray.origin + rayDirection * distance;
    final t = 1 - newDistance / distance;
    target = target + (anchor - target) * t;
    distance = newDistance;
  }

  /// Item 6's actual zoom - [zoomTowardScreenPoint]'s FOV-based replacement
  /// for scroll-wheel zoom under [isPerspective] (see [fovRadiansY]'s own
  /// doc comment for why). [distance] is untouched - the camera itself
  /// never moves - only [fovRadiansY] narrows/widens, exactly the "the part
  /// gets bigger" lens-zoom feel a physical camera's zoom lens gives, as
  /// opposed to the "camera flies through the part" dolly-zoom feel
  /// [zoomTowardScreenPoint] gives.
  ///
  /// Same cursor-anchoring approach as [zoomTowardScreenPoint], with the
  /// scale factor recast in FOV terms: [zoomTowardScreenPoint] nudges
  /// [target] toward [anchor] by the same fraction the *world-space extent
  /// visible at [target]'s own depth* just shrank by, which under a
  /// [distance]-based dolly is `1 - newDistance / distance` (that extent is
  /// directly proportional to [distance] at fixed FOV). Under an
  /// FOV-based zoom with [distance] fixed instead, that same visible
  /// extent is directly proportional to `tan(fovRadiansY / 2)` instead (a
  /// standard property of a perspective frustum - the half-height visible
  /// at any given depth is `depth * tan(halfFovY)`), so the fraction here is
  /// `1 - tan(newFov / 2) / tan(fovRadiansY / 2)` - the exact FOV-terms
  /// counterpart of the same formula, not a separate derivation.
  void zoomFovTowardScreenPoint(double scaleFactor, Offset screenPoint, Size viewportSize) {
    final newFov = (fovRadiansY * scaleFactor).clamp(minFovRadiansY, maxFovRadiansY);
    if (newFov == fovRadiansY) return;
    final ray = cameraFor(viewportSize).screenPointToRay(screenPoint, viewportSize);
    final rayDirection = ray.direction.normalized();
    final anchor = ray.origin + rayDirection * distance;
    final t = 1 - math.tan(newFov / 2) / math.tan(fovRadiansY / 2);
    target = target + (anchor - target) * t;
    fovRadiansY = newFov;
  }

  /// [zoomFovTowardScreenPoint]'s orthographic counterpart - narrows/widens
  /// [halfHeight] instead of [fovRadiansY], with [distance] equally
  /// untouched. [halfHeight] (unlike [fovRadiansY]) already scales the
  /// visible extent *linearly*, exactly like [distance] did for
  /// [zoomTowardScreenPoint] - so this reuses that same fraction formula
  /// directly (`1 - newHalfHeight / halfHeight`), no `tan` conversion
  /// needed.
  void zoomHalfHeightTowardScreenPoint(double scaleFactor, Offset screenPoint, Size viewportSize) {
    final newHalfHeight = (halfHeight * scaleFactor).clamp(minHalfHeight, maxHalfHeight);
    if (newHalfHeight == halfHeight) return;
    final ray = cameraFor(viewportSize).screenPointToRay(screenPoint, viewportSize);
    final rayDirection = ray.direction.normalized();
    final anchor = ray.origin + rayDirection * distance;
    final t = 1 - newHalfHeight / halfHeight;
    target = target + (anchor - target) * t;
    halfHeight = newHalfHeight;
  }

  /// Scales [nearClip]/[farClip] and [minDistance]/[maxDistance] to [radius]
  /// (a body's bounding-sphere radius - see [boundsOfMesh]), so a large
  /// model is never far-clipped, the near clip plane (and so the zoom-in
  /// limit) shrinks for a small model instead of staying at a one-size-
  /// fits-all distance, and zooming out always stops a sensible distance
  /// from the current geometry. A non-positive [radius] (no body yet, or an
  /// empty one - [boundsOfMesh] returns `null` in that case) falls back to
  /// the `default*` constants instead. [distance] is re-clamped to the new
  /// bounds immediately, so a body shrinking never leaves the camera further
  /// out than [maxDistance] now allows.
  ///
  /// [center] is the same bounding sphere's own center - stored as
  /// [sceneCenter]/[sceneRadius] for [effectiveNearClip] to use, entirely
  /// separate from [target] (which panning can move away from the actual
  /// geometry). Defaults to the origin when omitted or when [radius] is
  /// non-positive.
  void setZoomBoundsForRadius(double radius, {vm.Vector3? center}) {
    // Bug fix ("zoom level changes when hiding/showing the only part in an
    // assembly"): a non-positive [radius] used to always fall through to the
    // generic `default*` bounds below and re-clamp [distance] into them -
    // correct the first time this is ever called (nothing real to derive
    // bounds from yet), but wrong once [sceneRadius] is already positive:
    // that only happens when every instance/body that contributed to it has
    // gone invisible (e.g. hiding the assembly's only part), not when the
    // geometry itself stopped existing. Keep the last-known-good bounds/
    // distance untouched in that case rather than snapping the camera into
    // the unrelated 5-300 default window - showing the part again
    // immediately recomputes the real bounds on the next call.
    if (radius <= 0 && sceneRadius > 0) return;
    sceneRadius = radius > 0 ? radius : 0;
    sceneCenter = sceneRadius > 0 ? (center ?? vm.Vector3.zero()) : vm.Vector3.zero();
    if (radius > 0) {
      farClip = math.max(_minFarClip, radius * _farClipRadiusFactor);
      nearClip = farClip / _nearFarRatio;
      minDistance = nearClip * _minDistanceNearClipFactor;
      maxDistance = radius * _maxDistanceRadiusFactor;
    } else {
      nearClip = defaultNearClip;
      farClip = defaultFarClip;
      minDistance = defaultMinDistance;
      maxDistance = defaultMaxDistance;
    }
    distance = distance.clamp(minDistance, maxDistance);

    // Item 6: [fovRadiansY]/[halfHeight]'s own bounds, scaled the same way
    // [minDistance]/[maxDistance] just were - see [fovRadiansY]'s own doc
    // comment for the world-space-visible-height conversion this uses.
    // Clamp-only, exactly like [distance] just above: this must never reset
    // the user's current zoom back to a default just because the mesh
    // resynced (e.g. after every feature edit) - only narrow/widen which
    // zoom levels are *reachable* going forward.
    minHalfHeight = _halfHeightForDistance(minDistance);
    maxHalfHeight = _halfHeightForDistance(maxDistance);
    minFovRadiansY = _fovForHalfHeight(minHalfHeight, distance);
    maxFovRadiansY = _fovForHalfHeight(maxHalfHeight, distance);
    halfHeight = halfHeight.clamp(minHalfHeight, maxHalfHeight);
    fovRadiansY = fovRadiansY.clamp(minFovRadiansY, maxFovRadiansY);
  }

  /// Half the height of what the view shows at [target], in world units.
  double get visibleHalfHeight => isPerspective ? distance * math.tan(fovRadiansY / 2) : halfHeight;

  /// [setZoomBoundsForRadius] for a scene that turned out much smaller than the last one said: what is at [target] keeps its size on the
  /// screen, also where perspective brings the camera closer.
  void setZoomBoundsKeepingSize(double radius, {vm.Vector3? center}) {
    final half = visibleHalfHeight;
    setZoomBoundsForRadius(radius, center: center);
    if (isPerspective) fovRadiansY = _fovForHalfHeight(half, distance).clamp(minFovRadiansY, maxFovRadiansY);
  }

  /// Bug report 2026-12-29 ("the centre of orbit was way out and I could no longer keep the sketch on the screen"): zooming and panning move
  /// [target] across the view and never along it, so a target that a fit to something enormous had put far in front of or behind the sketch
  /// stayed there however far one zoomed back in, and the next orbit swung everything out of view. Slides [target] along the line of sight to
  /// the middle of what is seen of [lines] and [balls] (each a centre and a radius), when it is not already between the nearest and the
  /// farthest of it. The picture does not change: without perspective a slide along the line of sight shows nothing, and with it the camera
  /// stays where it is. When none of it is in the view, all of it counts. Returns whether the target moved.
  bool slideTargetToWhatIsSeen(
    Iterable<(vm.Vector3, vm.Vector3)> lines,
    double aspectRatio, {
    Iterable<(vm.Vector3, double)> balls = const [],
  }) {
    final right = _right, up = _up, towardsViewer = _direction;
    final slope = isPerspective ? math.tan(fovRadiansY / 2) : 0.0;
    // Half the height of the view [depth] nearer to the viewer than the target.
    double halfAt(double depth) => isPerspective ? (distance - depth) * slope : halfHeight;
    double? seenNear, seenFar, near, far;
    void note(double from, double to, {required bool seen}) {
      near = math.max(near ?? from, math.max(from, to));
      far = math.min(far ?? from, math.min(from, to));
      if (!seen) return;
      seenNear = math.max(seenNear ?? from, math.max(from, to));
      seenFar = math.min(seenFar ?? from, math.min(from, to));
    }

    for (final (a, b) in lines) {
      final p = a - target, q = b - target;
      final depthA = p.dot(towardsViewer), depthB = q.dot(towardsViewer);
      // The part of the line between the four edges of the view: how far each end is inside each edge changes evenly along the line.
      final halfA = halfAt(depthA), halfB = halfAt(depthB);
      final xA = p.dot(right), xB = q.dot(right), yA = p.dot(up), yB = q.dot(up);
      var from = 0.0, to = 1.0;
      for (final (insideA, insideB) in [
        (halfA * aspectRatio - xA, halfB * aspectRatio - xB),
        (halfA * aspectRatio + xA, halfB * aspectRatio + xB),
        (halfA - yA, halfB - yB),
        (halfA + yA, halfB + yB),
      ]) {
        if (insideA < 0 && insideB < 0) {
          to = -1;
        } else if (insideA < 0) {
          from = math.max(from, insideA / (insideA - insideB));
        } else if (insideB < 0) {
          to = math.min(to, insideA / (insideA - insideB));
        }
      }
      note(depthA, depthB, seen: false);
      if (from <= to) note(depthA + (depthB - depthA) * from, depthA + (depthB - depthA) * to, seen: true);
    }
    for (final (centre, radius) in balls) {
      final p = centre - target, depth = p.dot(towardsViewer), half = halfAt(depth);
      final seen = p.dot(right).abs() <= half * aspectRatio + radius && p.dot(up).abs() <= half + radius;
      note(depth - radius, depth + radius, seen: seen);
    }

    final nearest = seenNear ?? near, farthest = seenFar ?? far;
    if (nearest == null || farthest == null || (farthest <= 0 && nearest >= 0)) return false;
    final slide = (nearest + farthest) / 2;
    if (!slide.isFinite || (isPerspective && slide >= distance)) return false; // behind the viewer
    target = target + towardsViewer * slide;
    if (isPerspective) {
      distance -= slide;
      minFovRadiansY = _fovForHalfHeight(minHalfHeight, distance);
      maxFovRadiansY = _fovForHalfHeight(maxHalfHeight, distance);
    }
    return true;
  }

  /// Re-centers both the current and "Reset view" target on [newTarget] -
  /// called once the real geometry's bounds are known, since the
  /// placeholder box isn't centered at the world origin (see
  /// [boundsOfMesh]) and orbiting around (0,0,0) instead made it look
  /// like the model was rotating about one of its corners.
  void setTarget(vm.Vector3 newTarget) {
    target = newTarget;
    _defaultTarget = newTarget;
  }

  void reset() {
    orientation = _defaultOrientation();
    distance = _defaultDistance.clamp(minDistance, maxDistance);
    target = _defaultTarget;
    // Item 6: "Reset view" restores the *whole* default view, zoom lens
    // included - not just orientation/distance/target - so a scroll-zoomed
    // FOV/halfHeight doesn't linger through a reset.
    fovRadiansY = _defaultFovRadiansY.clamp(minFovRadiansY, maxFovRadiansY);
    halfHeight = _halfHeightForDistance(_defaultDistance).clamp(minHalfHeight, maxHalfHeight);
  }

  /// How far outside the scene's bounding sphere [keepOrbitOutsideScene] keeps the camera, as a multiple of
  /// [sceneRadius].
  static const double _orbitClearanceFactor = 1.1;

  /// The orbit distance below which the camera can end up INSIDE the scene's bounding sphere from some direction:
  /// the sphere's radius plus a margin, plus how far [target] currently sits from the sphere's centre (a panned view
  /// swings the camera on a sphere around [target], not around the scene). 0 when there is no scene yet.
  double get minOrbitDistanceOutsideScene =>
      sceneRadius <= 0 ? 0 : (target - sceneCenter).length + sceneRadius * _orbitClearanceFactor;

  /// Bug fix ("clipping when rotating a long part", perspective): [distance] is only ever set by [reset]/[frameRadius]
  /// (80 mm until then, whatever the part's size), so for a part longer than that the camera orbits INSIDE it - a 60 x
  /// 60 x 1500 mm bar contains the camera in ~9% of orientations, every end-on view among them - and nothing, not even
  /// a wider clip range, can show the inside of a wall as the outside. Raises [distance] until the orbit sphere
  /// clears the scene's bounding sphere ([minOrbitDistanceOutsideScene]), and narrows [fovRadiansY] by exactly the same
  /// ratio, so the world-space window visible at [target] (`distance * tan(fov / 2)`) - and so the on-screen size of
  /// what you are looking at, and the pan/zoom feel derived from it (see [_effectiveDistanceForPanSensitivity]) - is
  /// unchanged. The cost is a flatter perspective on long parts. Only ever moves the camera back, never in, and never
  /// past [maxDistance]; a no-op for any scene the camera already clears (every part smaller than ~70 mm across).
  /// Returns whether it changed anything. Deliberately NOT folded into [setZoomBoundsForRadius], which many callers
  /// (and tests) rely on to leave [distance] where it is.
  bool keepOrbitOutsideScene() {
    final needed = math.min(minOrbitDistanceOutsideScene, maxDistance);
    if (needed <= 0 || distance >= needed) return false;
    final scale = distance / needed;
    fovRadiansY = 2 * math.atan(math.tan(fovRadiansY / 2) * scale);
    distance = needed;
    minFovRadiansY = _fovForHalfHeight(minHalfHeight, distance);
    maxFovRadiansY = _fovForHalfHeight(maxHalfHeight, distance);
    fovRadiansY = fovRadiansY.clamp(minFovRadiansY, maxFovRadiansY);
    return true;
  }

  /// Keeps a body from touching the exact viewport edge once framed - purely
  /// cosmetic breathing room, not a correctness factor.
  static const double _frameRadiusPadding = 1.2;

  /// Sets [distance] to frame a sphere of [radius] within [viewportSize] -
  /// the auto-fit [reset] never actually did: [reset] alone only returns
  /// [distance] to [_defaultDistance], a fixed value tuned against the
  /// *reference planes'* own fixed size (see that constant's own doc
  /// comment), never the current body's actual size. On-device feedback: a
  /// body significantly larger than that tuning (e.g. an imported STEP file
  /// spanning 100+ world units) left "Reset View" pointed at a distance far
  /// too close to show any of it.
  ///
  /// Matches [orthographicCameraFor]'s identical 45-degree vertical FOV
  /// assumption (see its own doc comment) so perspective/orthographic frame
  /// the same body identically, and accounts for [viewportSize]'s aspect
  /// ratio the same way that function's `halfWidth = halfHeight *
  /// aspectRatio` does - a portrait viewport is width-limited, a landscape
  /// one height-limited, so this picks whichever bound is actually tighter
  /// rather than assuming a square viewport.
  ///
  /// No-op (leaves [distance]/[halfHeight] untouched) for a non-positive
  /// [radius] or an empty [viewportSize] - nothing meaningful to frame yet,
  /// same "caller falls back to the `default*` constants" contract
  /// [setZoomBoundsForRadius] already uses.
  ///
  /// Bug fix ("Reset view doesn't set the correct zoom level... too
  /// close"): this used to only ever set [distance] - correct for
  /// [isPerspective], but [isPerspective] defaults to `false` (see that
  /// field's own doc comment) and, more importantly, [halfHeight] stopped
  /// being *derived* from [distance] once Item 6 moved orthographic zoom
  /// onto its own independent state (see [halfHeight]'s own doc comment:
  /// "read directly ... instead of being derived from distance on every
  /// call the way it used to be"). This method's own doc comment above
  /// ("so perspective/orthographic frame the same body identically") never
  /// got updated for that - in orthographic mode [halfHeight] was left
  /// exactly wherever [reset] had just set it (`_halfHeightForDistance
  /// (_defaultDistance)`, a fixed value tuned for the reference planes' own
  /// small size), so "Reset view" had *no visible effect at all* on the
  /// actual rendered framing for any body/assembly bigger than that tuning
  /// - it looked "too close" because it was, literally unchanged from
  /// whatever a prior zoom-in had left it at. [halfHeight] needs no `tan`
  /// conversion the way [distance] does (it's already a world-space
  /// half-extent, with no perspective foreshortening to invert) - the same
  /// [limitingFraction] that scales [distance] by `1/tan(halfFovY)` instead
  /// divides [radius] directly.
  void frameRadius(double radius, Size viewportSize) {
    if (radius <= 0 || viewportSize.isEmpty) return;
    const halfFovY = 45 * math.pi / 180 / 2;
    final aspectRatio = viewportSize.width / viewportSize.height;
    final limitingFraction = math.min(1.0, aspectRatio);
    final limitingTan = math.tan(halfFovY) * limitingFraction;
    distance = (radius * _frameRadiusPadding / limitingTan).clamp(minDistance, maxDistance);
    halfHeight = (radius * _frameRadiusPadding / limitingFraction).clamp(minHalfHeight, maxHalfHeight);
  }
}

/// The camera orientation that looks straight at [plane] for the
/// camera-animation-into-Sketch feature, Orbit View's entry pose, and the
/// shaded-body-behind-canvas backdrop.
///
/// **2026-07-22 update**: the render-time formula this function targets
/// changed. It used to solve for `renderRight = up.cross(forward)`/
/// `renderUp = forward.cross(right)` - `flutter_scene`'s own `PerspectiveCamera`
/// convention, confirmed (by reading its actual source,
/// `package:flutter_scene/src/camera.dart`'s `_matrix4LookAt`) to be a real,
/// confirmed bug: `up.cross(forward)` is the wrong cross-product order for a
/// right-handed view space (`up.cross(forward) = -(forward.cross(up))` for
/// *any* up/forward - a general identity, not a one-off case), producing a
/// genuine, un-rotatable mirror image for every camera built through it. See
/// `orthographic_camera.dart`'s `correctedLookAt` for the full derivation and
/// on-device confirmation (a labeled SolidWorks STEP import and a from-
/// scratch DIDSA-CAD Boss both mirrored, independent of that bug, and
/// unrelated to any world-space/backend data - `plane_geometry.py`'s sketch
/// basis and the STEP import/export paths are all independently verified
/// clean). [OrbitCamera.cameraFor] now returns [FixedPerspectiveCamera],
/// which fixes this at its root (`renderRight = forward.cross(up)`) - so
/// this function's own target formula moves with it, below.
///
/// On-device feedback (2026-07-10, predates the above): re-opening a Sketch
/// on an existing Body showed the shaded backdrop's own rendering mirrored
/// left/right against its *own* ghost outline (the same body's edges,
/// projected onto the plane via [SketchPlaneBasis] - a plain CPU dot-product,
/// no camera involved) - the version of this function *before* that fix
/// verified [OrbitCamera]'s own `right`/`up`/`direction` getters directly
/// against `SketchPlaneBasis.fixed(plane)`, which isn't actually what
/// renders (`OrbitCamera.right` is the camera's own local-frame vector, not
/// flutter_scene's independently-rederived render-time right - `triad.dart`'s
/// world compass already knew this, which is why the compass rendered
/// correctly all along while this function's plane-facing views didn't).
/// That fix targeted the true (then-buggy) render-time formula directly
/// instead - correct methodology, now re-targeted at the *actual-correct*
/// render-time formula per the update above, with the exact same "solve
/// [vm.Quaternion.rotated]'s known `R(q^-1)` convention directly via a
/// rotation matrix rather than hand-composed axis-angle quaternions" approach
/// (see git history for the original, now-superseded derivation this one
/// replaces).
///
/// A camera with `renderRight = basis.xAxis` and `renderUp = basis.yAxis`
/// now (post-fix) views from the *[basis.normal]-side* of the plane (`forward
/// = renderRight x renderUp = basis.xAxis x basis.yAxis = basis.normal`, so
/// the camera physically sits at `target + basis.normal * distance`, looking
/// back through -normal at the plane's front face - the intuitive side,
/// unlike the pre-fix version's `target - basis.normal * distance`) -
/// `SketchPlaneBasis` is always right-handed (`xAxis x yAxis = normal`,
/// confirmed for all three planes by the backend's own
/// `test_xz_basis_is_now_right_handed` and true by construction client-side
/// too - see [SketchPlaneBasis.fixed]'s own values), and the camera's own
/// [FixedPerspectiveCamera] view space now matches that same handedness, so
/// the two agree directly rather than needing a compensating negation.
///
/// Bug fix (on-device feedback: "the animation to sketch has dropped
/// working and should account for user selected sketch orientation"):
/// [flip]/[rotationQuarterTurns] default to the identity (matching every
/// pre-existing call site's behaviour unchanged), but a caller framing a
/// Sketch that has its own non-default orientation (see
/// `SketchDto.flip`/`SketchDto.rotationQuarterTurns`) should pass it
/// through here - otherwise the camera frames the plane's *raw* basis
/// while the Sketch's own geometry (and its Extrude) is actually embedded
/// via the *oriented* one, a mismatch between "which way the camera is
/// looking" and "which way the content is actually laid out".
vm.Quaternion orientationFacingPlane(
  ReferencePlaneKind plane, {
  bool flip = false,
  int rotationQuarterTurns = 0,
}) =>
    orientationFacingBasis(
      SketchPlaneBasis.oriented(plane, flip: flip, rotationQuarterTurns: rotationQuarterTurns),
    );

/// [orientationFacingPlane]'s own math, generalized to any [SketchPlaneBasis]
/// - not just one of the three fixed [ReferencePlaneKind]s - so a custom
/// (Feature-anchored) plane Sketch's Orbit View can frame it exactly the same
/// way a fixed-plane Sketch's already does (see [PartViewport.
/// initialViewBasis]/[PartViewportState.animateToBasis]). [orientationFacingPlane]
/// is now just this applied to [SketchPlaneBasis.oriented]'s result - every
/// word of this function's own derivation above still applies verbatim,
/// [basis] is just handed in directly instead of built from a
/// [ReferencePlaneKind] first.
///
/// Bug fix (on-device feedback - camera calibration, "8 possible
/// orientations for each plane" not all working correctly): [basis.flip]
/// makes [basis.xAxis]/[basis.yAxis] a *left-handed* pair relative to
/// [basis.normal] - confirmed by computing `xAxis.cross(yAxis)` directly
/// (not assumed): it equals `-basis.normal` whenever flip is applied, for
/// every plane, regardless of rotation. `Quaternion.fromRotation` can only
/// represent a proper rotation (determinant +1); handed a matrix built from
/// [basis.normal] directly whenever that's left-handed relative to
/// xAxis/yAxis, it silently produced an incorrect result instead of the
/// intended flipped/mirrored view - this is what made every previous
/// per-plane flip default an unpredictable moving target. Fixed by deriving
/// the camera's own viewing direction from the basis's own *actual*
/// handedness (`xAxis.cross(yAxis)`) instead of trusting [basis.normal]
/// blindly - a no-op for every already-correct (right-handed, unflipped)
/// case, since `xAxis.cross(yAxis) == basis.normal` there by construction;
/// only changes anything for a flipped (left-handed) basis, exactly the
/// case that was broken.
///
/// **2026-07-22**: `targetRight`/`targetBack` no longer negate
/// [basis.xAxis]/`effectiveNormal` - those negations existed solely to
/// compensate for the render-time mirror described in this function's own
/// doc comment above, now fixed at its actual root
/// ([FixedPerspectiveCamera]) instead of here. Removing them keeps this
/// function's own external contract identical (`renderRight` still equals
/// `basis.xAxis`, `renderUp` still equals `basis.yAxis`, for every plane/
/// flip/rotation) - only the internal target-back/right values (and which
/// physical side of the plane the camera ends up on) changed; every caller
/// of [orientationFacingPlane]/[orientationFacingBasis] should see the exact
/// same on-screen result as before this update, just against a renderer
/// that no longer needs correcting.
vm.Quaternion orientationFacingBasis(SketchPlaneBasis basis) {
  final targetRight = basis.xAxis;
  final targetUp = basis.yAxis;
  final effectiveNormal = basis.xAxis.cross(basis.yAxis);
  final targetBack = effectiveNormal;
  final rotation = vm.Matrix3.columns(
    vm.Vector3(targetRight.x, targetUp.x, targetBack.x),
    vm.Vector3(targetRight.y, targetUp.y, targetBack.y),
    vm.Vector3(targetRight.z, targetUp.z, targetBack.z),
  );
  return vm.Quaternion.fromRotation(rotation);
}
