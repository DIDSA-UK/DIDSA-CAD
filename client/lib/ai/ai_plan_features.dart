// What a plan needs from the backend, and whether the backend says it has it (B5, docs/assembly-perf-mates-and-ui-plan.md).
//
// An imported AI zip is built against whatever backend the app is connected to. An older backend fails each mate on its own
// ("face_selector.normal is not a field", "occurrence not found" for an `outer/inner` path) and the user cannot tell why.
// `GET /health` lists `api_features`; this file maps what a plan uses to those names, so the AI screen can say "the backend is
// older than this app" once, before it starts.
import 'ai_plan.dart';

/// A mate reference's `face_selector` carries `normal` (a sloped face).
const String kFeatureFaceSelectorNormal = 'ai_plan.face_selector.normal';

/// A mate reference is a path into a placed sub-assembly (`outer/inner`).
const String kFeatureMatePaths = 'ai_plan.mate_paths';

/// Origin scope O3b: the backend's `origin.references` (`PointRef.fixed_point`, `AxisRef.fixed_axis` beyond a pattern direction, a mate's
/// `axis_ref`, Revolve's `axis`): an origin point or axis in a mate, a fixed axis for a revolve, a circular pattern's axis or a
/// move_body's rotation axis, the origin as a three-point plane's point.
const String kFeatureOriginReferences = 'origin.references';

/// docs/extrude-scope.md, in a plan's steps: a wall (`thickness` on extrude, revolve, sweep), an extrude's draft, its `through_all`, and
/// its `direction`. A backend without them ignores the fields and would build something else.
const String kFeatureThinWall = 'ai_plan.thin_wall';
const String kFeatureDraft = 'ai_plan.draft';
const String kFeatureThroughAll = 'ai_plan.through_all';
const String kFeatureDirection = 'ai_plan.direction';
/// A `sketch_3d` step, and a Sweep along its lines (docs/3d-sketch-scope.md).
const String kFeatureAiSketch3D = 'ai_plan.sketch_3d';
/// A `fabrication` step: a frame of catalogue sections along a `sketch_3d`'s lines (docs/fabrications-worker-briefs.md, G).
const String kFeatureAiFabrication = 'ai_plan.fabrication';
const Set<String> kExtrudePlanFeatures = {kFeatureThinWall, kFeatureDraft, kFeatureThroughAll, kFeatureDirection};

/// The backend features [plan] depends on, as `/health` names them.
Set<String> requiredApiFeatures(AiGenerationPlan plan) {
  final needed = <String>{};
  for (final step in plan.steps) {
    final usesOrigin = switch (step) {
      AiRevolveStep() => step.axis.fixedAxis != null,
      AiPatternStep() => step.axis?.fixedAxis != null,
      AiMoveBodyStep() => step.rotationAxis?.fixedAxis != null,
      AiCreatePlaneStep() => step.pointRefs.any((p) => p.isOrigin),
      _ => false,
    };
    if (usesOrigin) needed.add(kFeatureOriginReferences);
    final thickness = switch (step) {
      AiExtrudeStep() => step.thickness,
      AiRevolveStep() => step.thickness,
      AiSweepStep() => step.thickness,
      _ => null,
    };
    if (thickness != null) needed.add(kFeatureThinWall);
    if (step is AiSketch3DStep) needed.add(kFeatureAiSketch3D);
    if (step is AiFabricationStep) needed.add(kFeatureAiFabrication);
    if (step is AiExtrudeStep) {
      if (step.draftAngle != null) needed.add(kFeatureDraft);
      if (step.endType == AiExtrudeEnd.throughAll) needed.add(kFeatureThroughAll);
      if (step.direction != null) needed.add(kFeatureDirection);
    }
  }
  for (final step in plan.steps.whereType<AiMateStep>()) {
    for (final ref in step.references) {
      if (ref.faceSelector?['normal'] != null) needed.add(kFeatureFaceSelectorNormal);
      if (ref.occurrenceId.contains('/')) needed.add(kFeatureMatePaths);
      if (ref.axisRef != null || ref.pointRef?.fixedPoint != null) needed.add(kFeatureOriginReferences);
    }
  }
  return needed;
}

/// The features [plan] needs that the backend does not list, sorted. [backendFeatures] null means the backend could not be asked
/// (a failed call): nothing is claimed missing then. An empty set is a backend that answered without `api_features` (an older
/// one), so everything the plan needs is missing.
List<String> missingApiFeatures(AiGenerationPlan plan, Set<String>? backendFeatures) {
  if (backendFeatures == null) return const [];
  return (requiredApiFeatures(plan).difference(backendFeatures)).toList()..sort();
}

/// What the screen tells the user when [missing] is not empty.
String backendTooOldMessage(List<String> missing) =>
    'The backend is older than this app: update it to build this plan (it lacks ${missing.join(', ')}).';

/// ... and when the backend could not be asked, for a plan an older one would build wrongly without a word ([kExtrudePlanFeatures]).
const String kBackendNotAskedMessage =
    'The backend did not say what it can do, so nothing was built: an older one would make a different shape. Check the connection and try again.';
