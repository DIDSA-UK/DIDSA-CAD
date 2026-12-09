/// Which Points a Constraint references: the one piece of the old client-side DOF analysis that is not a count.
///
/// The client no longer counts degrees of freedom. Whether an entity is fully constrained is the backend's word: the last
/// solve's `free_point_ids` (`SolveResultDto.freePointIds`) and exact `dof` (see `SketchController.isEntityFullyConstrained`
/// and `isFullyConstrained`). A per-constraint-type count cannot tell an independent constraint from a redundant one, so it
/// went green with freedom left (docs/bug-report-2026-12-03-sketch-dof-plan.md, "The DOF problem"). What stays here is
/// [describeConstraint], which maps a Constraint to the Points it touches, for colouring the entities the solver blamed
/// for a failed solve red.
library;

import '../api/sketch_api_client.dart';

/// Resolves a Constraint to its backend `type` discriminator string and every Point id it references,
/// resolving a line-pair Constraint's Lines to their endpoint Point ids
/// via [lineStartPointId]/[lineEndPointId]. `sketch_controller.dart` uses it to map the backend's own `solver_reported_failed_
/// constraint_ids` (see `SolveResultDto`) back to the Point ids those
/// Constraints reference, for colouring the entities responsible for an
/// actual numeric solve failure.
///
/// [ConstraintDto] carries no `type` field client-side - only
/// `ConstraintDto.fromJson`'s switch statement (sketch_api_client.dart)
/// ever sees the backend's raw JSON discriminator, so it has to be
/// re-derived here from each concrete subclass.
///
/// The client's DTOs for the line-pair types (angle/parallel/
/// perpendicular/equal_length/collinear/line_distance) only carry Line
/// ids, unlike the backend's own internal model (constraints.py captures
/// each Line's endpoint ids directly at creation time for the solver's
/// benefit - see e.g. `AngleConstraint.line1_start_id`), since the API
/// response shape (schemas.py's `AngleConstraintResponse` etc.) never
/// exposed them.
({String type, List<String> pointIds}) describeConstraint(
  ConstraintDto constraint,
  Map<String, String> lineStartPointId,
  Map<String, String> lineEndPointId,
) {
  List<String> ofLines(String line1Id, String line2Id) {
    final ids = <String>[];
    final l1Start = lineStartPointId[line1Id];
    final l1End = lineEndPointId[line1Id];
    final l2Start = lineStartPointId[line2Id];
    final l2End = lineEndPointId[line2Id];
    if (l1Start != null) ids.add(l1Start);
    if (l1End != null) ids.add(l1End);
    if (l2Start != null) ids.add(l2Start);
    if (l2End != null) ids.add(l2End);
    return ids;
  }

  List<String> ofLine(String lineId, String pointId) {
    final ids = <String>[pointId];
    final start = lineStartPointId[lineId];
    final end = lineEndPointId[lineId];
    if (start != null) ids.add(start);
    if (end != null) ids.add(end);
    return ids;
  }

  if (constraint is DistanceConstraintDto) {
    return (type: 'distance', pointIds: [constraint.pointAId, constraint.pointBId]);
  }
  if (constraint is VerticalConstraintDto) {
    return (type: 'vertical', pointIds: [constraint.pointAId, constraint.pointBId]);
  }
  if (constraint is HorizontalConstraintDto) {
    return (type: 'horizontal', pointIds: [constraint.pointAId, constraint.pointBId]);
  }
  if (constraint is CoincidentConstraintDto) {
    return (type: 'coincident', pointIds: [constraint.pointAId, constraint.pointBId]);
  }
  if (constraint is ConcentricConstraintDto) {
    return (type: 'concentric', pointIds: [constraint.center1PointId, constraint.center2PointId]);
  }
  if (constraint is AngleConstraintDto) {
    return (type: 'angle', pointIds: ofLines(constraint.line1Id, constraint.line2Id));
  }
  if (constraint is ParallelConstraintDto) {
    return (type: 'parallel', pointIds: ofLines(constraint.line1Id, constraint.line2Id));
  }
  if (constraint is PerpendicularConstraintDto) {
    return (type: 'perpendicular', pointIds: ofLines(constraint.line1Id, constraint.line2Id));
  }
  if (constraint is EqualLengthConstraintDto) {
    return (type: 'equal_length', pointIds: ofLines(constraint.line1Id, constraint.line2Id));
  }
  if (constraint is CollinearConstraintDto) {
    return (type: 'collinear', pointIds: ofLines(constraint.line1Id, constraint.line2Id));
  }
  if (constraint is LineDistanceConstraintDto) {
    return (type: 'line_distance', pointIds: ofLines(constraint.line1Id, constraint.line2Id));
  }
  if (constraint is PointLineDistanceConstraintDto) {
    return (
      type: 'point_line_distance',
      pointIds: ofLine(constraint.lineId, constraint.pointId),
    );
  }
  if (constraint is AtMidpointConstraintDto) {
    return (type: 'at_midpoint', pointIds: ofLine(constraint.lineId, constraint.pointId));
  }
  if (constraint is TangentConstraintDto) {
    final ids = [constraint.centerPointId, constraint.radiusPointId];
    final start = lineStartPointId[constraint.lineId];
    final end = lineEndPointId[constraint.lineId];
    if (start != null) ids.add(start);
    if (end != null) ids.add(end);
    return (type: 'tangent', pointIds: ids);
  }
  if (constraint is CurveTangentConstraintDto) {
    return (
      type: 'curve_tangent',
      pointIds: [constraint.center1PointId, constraint.center2PointId, constraint.sharedPointId],
    );
  }
  if (constraint is EqualRadiusConstraintDto) {
    return (
      type: 'equal_radius',
      pointIds: [
        constraint.center1PointId,
        constraint.radius1PointId,
        constraint.center2PointId,
        constraint.radius2PointId,
      ],
    );
  }
  if (constraint is SplineTangentConstraintDto) {
    return (
      type: 'spline_tangent',
      pointIds: [
        constraint.segmentAP0,
        constraint.segmentAP1,
        constraint.segmentAP2,
        constraint.segmentAP3,
        constraint.segmentBP1,
        constraint.segmentBP2,
        constraint.segmentBP3,
      ],
    );
  }
  if (constraint is ArcLengthConstraintDto) {
    return (type: 'arc_length', pointIds: [constraint.centerPointId, constraint.startPointId, constraint.endPointId]);
  }
  if (constraint is HorizontalAngleConstraintDto) {
    return (type: 'horizontal_angle', pointIds: [constraint.lineStartId, constraint.lineEndId]);
  }
  if (constraint is PointAngleConstraintDto) {
    return (type: 'point_angle', pointIds: [constraint.vertexPointId, constraint.point1Id, constraint.point2Id]);
  }
  if (constraint is LineCircleDistanceConstraintDto) {
    return (
      type: 'line_circle_distance',
      pointIds: [constraint.lineStartId, constraint.lineEndId, constraint.centerPointId, constraint.radiusPointId],
    );
  }
  if (constraint is CircleCircleDistanceConstraintDto) {
    return (
      type: 'circle_distance',
      pointIds: [constraint.center1PointId, constraint.radius1PointId, constraint.center2PointId, constraint.radius2PointId],
    );
  }
  if (constraint is PointCircleDistanceConstraintDto) {
    return (type: 'point_circle_distance', pointIds: [constraint.pointId, constraint.centerPointId, constraint.radiusPointId]);
  }
  if (constraint is PointOnLineConstraintDto) {
    return (type: 'point_on_line', pointIds: ofLine(constraint.lineId, constraint.pointId));
  }
  if (constraint is PointOnCircleConstraintDto) {
    return (
      type: 'point_on_circle',
      pointIds: [constraint.pointId, constraint.centerPointId, constraint.radiusPointId],
    );
  }
  if (constraint is PointOnEllipseConstraintDto) {
    return (
      type: 'point_on_ellipse',
      pointIds: [
        constraint.pointId,
        constraint.centerPointId,
        constraint.majorPointId,
        constraint.minorPointId,
      ],
    );
  }
  return (type: '', pointIds: const []);
}
