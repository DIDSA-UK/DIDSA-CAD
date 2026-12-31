import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:vector_math/vector_math.dart' as vm;

import '../config.dart';
import '../fabrication/fabrication_state.dart' show FabricationAnswer;
import 'import_assembly_dto.dart';
import 'sketch_3d_api.dart' show Sketch3DAnswer;
import 'part_mesh_store.dart';
import 'sketch_api_client.dart' show ApiException, decodeOrUnreadable;

export 'import_assembly_dto.dart';

/// Wire counterpart of the backend's `MaterialAssignmentSchema` - a
/// resolved `(materialId, name, densityGCm3)` assignment, distinct from the
/// client-local `Material` (`material.dart`)'s own full library entry (8
/// additional optional stress-analysis fields the backend never sees).
class MaterialAssignmentDto {
  final String materialId;
  final String name;
  final double densityGCm3;

  const MaterialAssignmentDto({required this.materialId, required this.name, required this.densityGCm3});

  factory MaterialAssignmentDto.fromJson(Map<String, dynamic> json) => MaterialAssignmentDto(
        materialId: json['material_id'] as String,
        name: json['name'] as String,
        densityGCm3: (json['density_g_cm3'] as num).toDouble(),
      );

  Map<String, dynamic> toJson() => {'material_id': materialId, 'name': name, 'density_g_cm3': densityGCm3};
}

/// Part Properties (MBD metadata) + material assignment - see the backend's
/// `PartResponse`/`Part` for the STEP-portable-vs-DIDSA-CAD-only field
/// split ([remarks]/[supplier]/[supplierPartNumber] never reach STEP).
class PartDto {
  final String id;
  final String name;
  final List<String> featureIds;

  /// Assembly support (`docs/assembly-scope.md`): cheap id-only summaries,
  /// mirroring [featureIds]' own "ids here, full detail via
  /// [DocumentApiClient.listOccurrences]/[listMates]" split. Can both be
  /// non-empty on the same Part [featureIds] is, at the same time -
  /// features and assembly structure coexist (decision #2).
  final List<String> occurrenceIds;
  final List<String> mateIds;

  /// Phase 7 (`docs/assembly-scope.md` §3 item 7): same cheap id-only
  /// summary split as [occurrenceIds]/[mateIds] above.
  final List<String> componentPatternIds;

  final String? partNumber;
  final String? description;
  final String? revision;
  final String? remarks;
  final String? supplier;
  final String? supplierPartNumber;
  final MaterialAssignmentDto? defaultMaterial;
  final Map<String, MaterialAssignmentDto> bodyMaterialAssignments;

  /// Hide / Show, saved with the Part (`PATCH /parts/{id}/visibility`): the Features the user has hidden (the Origin items are
  /// [hiddenOriginItems]).
  final List<String> hiddenFeatureIds;

  /// The Bodies hidden one by one (`<feature id>#0`...), of Features that made several and are not hidden themselves.
  final List<String> hiddenBodyIds;

  /// Origin O3a: which of the seven Origin items are hidden ([kOriginItemIds]: `"origin"`, `"x"`, `"y"`, `"z"`, `"XY"`, `"XZ"`,
  /// `"YZ"`), from `hidden_origin_items` (see [hiddenOriginItemsFromJson]).
  final Set<String> hiddenOriginItems;

  /// Which default planes are hidden: `"XY"`, `"XZ"`, `"YZ"` (the planes of [hiddenOriginItems]).
  Set<String> get hiddenReferencePlanes => hiddenOriginItems.where(kReferencePlaneApiValues.contains).toSet();

  /// All three default planes are hidden.
  bool get referencePlanesHidden => hiddenReferencePlanes.length >= kReferencePlaneApiValues.length;

  PartDto({
    required this.id,
    required this.name,
    required this.featureIds,
    this.occurrenceIds = const [],
    this.mateIds = const [],
    this.componentPatternIds = const [],
    this.partNumber,
    this.description,
    this.revision,
    this.remarks,
    this.supplier,
    this.supplierPartNumber,
    this.defaultMaterial,
    this.bodyMaterialAssignments = const {},
    this.hiddenFeatureIds = const [],
    this.hiddenBodyIds = const [],
    this.hiddenOriginItems = const {},
  });

  factory PartDto.fromJson(Map<String, dynamic> json) => PartDto(
        id: json['id'] as String,
        name: json['name'] as String,
        featureIds: (json['feature_ids'] as List).cast<String>(),
        occurrenceIds: (json['occurrence_ids'] as List? ?? const []).cast<String>(),
        mateIds: (json['mate_ids'] as List? ?? const []).cast<String>(),
        componentPatternIds: (json['component_pattern_ids'] as List? ?? const []).cast<String>(),
        partNumber: json['part_number'] as String?,
        description: json['description'] as String?,
        revision: json['revision'] as String?,
        remarks: json['remarks'] as String?,
        supplier: json['supplier'] as String?,
        supplierPartNumber: json['supplier_part_number'] as String?,
        defaultMaterial: json['default_material'] == null
            ? null
            : MaterialAssignmentDto.fromJson(json['default_material'] as Map<String, dynamic>),
        bodyMaterialAssignments: (json['body_material_assignments'] as Map<String, dynamic>? ?? {}).map(
          (k, v) => MapEntry(k, MaterialAssignmentDto.fromJson(v as Map<String, dynamic>)),
        ),
        hiddenFeatureIds: (json['hidden_feature_ids'] as List? ?? const []).cast<String>(),
        hiddenBodyIds: (json['hidden_body_ids'] as List? ?? const []).cast<String>(),
        hiddenOriginItems: hiddenOriginItemsFromJson(json),
      );
}

/// The three default planes' API values, in the order the build tree lists them.
const List<String> kReferencePlaneApiValues = ['XY', 'XZ', 'YZ'];

/// Origin O3a: the seven Origin items' API ids (`docs/origin-scope.md` section 3) - the point, the three axes, the three planes - in
/// the order the tree lists them.
const List<String> kOriginItemIds = ['origin', 'x', 'y', 'z', 'XY', 'XZ', 'YZ'];

/// Reads which Origin items are hidden from a Part or visibility response: `hidden_origin_items` (none hidden when absent).
Set<String> hiddenOriginItemsFromJson(Map<String, dynamic> json) {
  final list = json['hidden_origin_items'];
  if (list is List) return list.whereType<String>().where(kOriginItemIds.contains).toSet();
  return <String>{};
}

/// `PATCH /parts/{part_id}/visibility` response: a Part's whole Hide / Show state. The client replaces its copy with this,
/// it never patches it.
class PartVisibilityDto {
  final Set<String> hiddenFeatureIds;

  /// As [PartDto.hiddenBodyIds] (empty from a server without `visibility.bodies`).
  final Set<String> hiddenBodyIds;

  /// Origin O3a: the hidden Origin items (as [PartDto.hiddenOriginItems]).
  final Set<String> hiddenOriginItems;

  const PartVisibilityDto({required this.hiddenFeatureIds, this.hiddenBodyIds = const {}, this.hiddenOriginItems = const {}});

  /// The hidden default planes (the planes of [hiddenOriginItems]).
  Set<String> get hiddenReferencePlanes => hiddenOriginItems.where(kReferencePlaneApiValues.contains).toSet();

  /// All three default planes are hidden.
  bool get referencePlanesHidden => hiddenReferencePlanes.length >= kReferencePlaneApiValues.length;

  factory PartVisibilityDto.fromJson(Map<String, dynamic> json) => PartVisibilityDto(
        hiddenFeatureIds: ((json['hidden_feature_ids'] as List? ?? const []).cast<String>()).toSet(),
        hiddenBodyIds: ((json['hidden_body_ids'] as List? ?? const []).cast<String>()).toSet(),
        hiddenOriginItems: hiddenOriginItemsFromJson(json),
      );
}

/// `GET /parts/{part_id}/mass-properties` response - volume (mm^3)/mass (g)
/// for every current Body, keyed by Body id.
class MassPropertiesDto {
  final Map<String, double> bodyVolumes;
  final Map<String, double> bodyMasses;

  const MassPropertiesDto({required this.bodyVolumes, required this.bodyMasses});

  factory MassPropertiesDto.fromJson(Map<String, dynamic> json) => MassPropertiesDto(
        bodyVolumes: (json['body_volumes'] as Map<String, dynamic>).map((k, v) => MapEntry(k, (v as num).toDouble())),
        bodyMasses: (json['body_masses'] as Map<String, dynamic>).map((k, v) => MapEntry(k, (v as num).toDouble())),
      );
}

/// C2: the wire (JSON) counterpart to the backend's `SubShapeRefSchema` -
/// `{body_id, shape_type, index}`. Plain data, `toJson`/`fromJson` only -
/// this is a value type sent/received as-is, no client-side resolution
/// logic of its own (that's the backend's job).
class SubShapeRefDto {
  final String bodyId;
  final String shapeType;
  final int index;

  const SubShapeRefDto({required this.bodyId, required this.shapeType, required this.index});

  factory SubShapeRefDto.fromJson(Map<String, dynamic> json) => SubShapeRefDto(
        bodyId: json['body_id'] as String,
        shapeType: json['shape_type'] as String,
        index: json['index'] as int,
      );

  Map<String, dynamic> toJson() => {'body_id': bodyId, 'shape_type': shapeType, 'index': index};
}

/// Feature 3 (Chamfer angle + flip): the wire counterpart to the backend's
/// `ChamferEdgeOptionsSchema` - one per-edge override on a Chamfer, keyed
/// (in [FeatureDto.edgeOptions]) by index into [FeatureDto.edgeRefs].
/// [angle] is in degrees (exclusive `(0, 180)`); null means the edge keeps
/// the symmetric distance-only chamfer. [flip] swaps which of the edge's two
/// adjacent faces the distance/angle is measured from. [faceRef] pins an
/// explicit reference face (null = the backend's deterministic default).
class ChamferEdgeOptionsDto {
  final SubShapeRefDto? faceRef;
  final double? angle;
  final bool flip;

  const ChamferEdgeOptionsDto({this.faceRef, this.angle, this.flip = false});

  factory ChamferEdgeOptionsDto.fromJson(Map<String, dynamic> json) => ChamferEdgeOptionsDto(
        faceRef: json['face_ref'] == null
            ? null
            : SubShapeRefDto.fromJson(json['face_ref'] as Map<String, dynamic>),
        angle: (json['angle'] as num?)?.toDouble(),
        flip: json['flip'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
        if (faceRef != null) 'face_ref': faceRef!.toJson(),
        if (angle != null) 'angle': angle,
        'flip': flip,
      };
}

/// Feature 3: `{index: options}` -> the JSON object shape the backend
/// expects (string keys).
Map<String, dynamic> _chamferEdgeOptionsToJson(Map<int, ChamferEdgeOptionsDto> options) =>
    {for (final e in options.entries) '${e.key}': e.value.toJson()};

/// Assembly-testing bug fix: the wire counterpart to the backend's
/// `MeasureEntityRefSchema` - `occurrenceId` (`""` for the currently-open
/// Part's own root content, mirroring [MateEntityRefDto]'s identical
/// convention; non-empty for a placed Occurrence's own geometry) plus the
/// sub-shape itself. Previously `DocumentApiClient.measure` sent bare
/// [SubShapeRefDto]s only, always resolved against the URL's own `partId` -
/// a face picked on a placed Occurrence (a *different* Part's own body
/// cache) could never resolve, always a `missing_reference` 422.
class MeasureEntityRefDto {
  final String occurrenceId;

  /// A Body sub-shape, or null when [originItem] is given (exactly one of the two).
  final SubShapeRefDto? subshapeRef;

  /// Origin O3a: an Origin item of the occurrence's Part ([kOriginItemIds]), placed by the occurrence's transform.
  final String? originItem;

  const MeasureEntityRefDto({required this.occurrenceId, this.subshapeRef, this.originItem})
      : assert((subshapeRef == null) != (originItem == null), 'give subshapeRef or originItem');

  Map<String, dynamic> toJson() => {
        'occurrence_id': occurrenceId,
        if (subshapeRef != null) 'subshape_ref': subshapeRef!.toJson(),
        if (originItem != null) 'origin_item': originItem,
      };
}

/// Measure tool: the wire counterpart to the backend's `AxisSchema` - a
/// circular edge's or cylindrical face's own fitted axis (origin + unit
/// direction), only ever set on [MeasurementResultDto.axis].
class AxisDto {
  final List<double> origin;
  final List<double> direction;

  const AxisDto({required this.origin, required this.direction});

  factory AxisDto.fromJson(Map<String, dynamic> json) => AxisDto(
        origin: (json['origin'] as List).map((v) => (v as num).toDouble()).toList(),
        direction: (json['direction'] as List).map((v) => (v as num).toDouble()).toList(),
      );
}

/// Measure tool: the wire counterpart to the backend's
/// `MeasurementResultSchema` - the response to `DocumentApiClient.measure`.
/// One flat, mostly-null shape (matching the backend schema's own
/// convention, e.g. [FeatureDto]) rather than a per-measurement-kind
/// subclass - which fields are non-null already fully describes what was
/// measured. See `app.document.measure.MeasurementResult` (backend) for
/// which fields are populated for which selection.
class MeasurementResultDto {
  // Single-entity fields.
  final List<double>? point;
  final double? length;
  final double? area;
  final double? radius;
  final double? diameter;
  final List<double>? center;
  final AxisDto? axis;
  final List<double>? normal;
  final List<double>? pointOnFace;
  // Two-entity fields - distance/pointA/pointB/delta are always set for a
  // 2-entity request; the rest only when the specific relationship holds.
  final double? distance;
  final List<double>? pointA;
  final List<double>? pointB;
  final List<double>? delta;
  final double? axisDistance;
  final bool? axesParallel;
  final double? normalDistance;
  final bool? facesParallel;

  /// Origin O3a: the angle (degrees, 0-90) between two lines, two planes or a line and a plane, when one of them is an Origin
  /// axis or plane.
  final double? angleDegrees;
  // Volume (mm^3)/mass (g) of every distinct Body among the request's refs,
  // keyed by Body id - see the backend's `MeasurementResultSchema` for the
  // exact population rules (a Body with no material assigned is simply
  // absent from [bodyMasses], not present with a null/zero value).
  final Map<String, double>? bodyVolumes;
  final Map<String, double>? bodyMasses;

  const MeasurementResultDto({
    this.point,
    this.length,
    this.area,
    this.radius,
    this.diameter,
    this.center,
    this.axis,
    this.normal,
    this.pointOnFace,
    this.distance,
    this.pointA,
    this.pointB,
    this.delta,
    this.axisDistance,
    this.axesParallel,
    this.normalDistance,
    this.facesParallel,
    this.angleDegrees,
    this.bodyVolumes,
    this.bodyMasses,
  });

  static Map<String, double>? _doubleMap(dynamic json) => json == null
      ? null
      : (json as Map<String, dynamic>).map((k, v) => MapEntry(k, (v as num).toDouble()));

  static List<double>? _vec(dynamic json) =>
      json == null ? null : (json as List).map((v) => (v as num).toDouble()).toList();

  factory MeasurementResultDto.fromJson(Map<String, dynamic> json) => MeasurementResultDto(
        point: _vec(json['point']),
        length: (json['length'] as num?)?.toDouble(),
        area: (json['area'] as num?)?.toDouble(),
        radius: (json['radius'] as num?)?.toDouble(),
        diameter: (json['diameter'] as num?)?.toDouble(),
        center: _vec(json['center']),
        axis: json['axis'] == null ? null : AxisDto.fromJson(json['axis'] as Map<String, dynamic>),
        normal: _vec(json['normal']),
        pointOnFace: _vec(json['point_on_face']),
        distance: (json['distance'] as num?)?.toDouble(),
        pointA: _vec(json['point_a']),
        pointB: _vec(json['point_b']),
        delta: _vec(json['delta']),
        axisDistance: (json['axis_distance'] as num?)?.toDouble(),
        axesParallel: json['axes_parallel'] as bool?,
        normalDistance: (json['normal_distance'] as num?)?.toDouble(),
        facesParallel: json['faces_parallel'] as bool?,
        angleDegrees: (json['angle_degrees'] as num?)?.toDouble(),
        bodyVolumes: _doubleMap(json['body_volumes']),
        bodyMasses: _doubleMap(json['body_masses']),
      );
}

/// C2: the wire counterpart to the backend's `SketchEntityRefSchema` (C1's
/// `SketchEntityRef`) - `{sketch_id, entity_type, entity_id}`. Note
/// [sketchId] is the real `app.sketch.models.Sketch` id, not a Feature id -
/// see `SelectionEntityRef.sketchFeatureId`'s own doc comment for why those
/// two are different ids that `PartScreen` has to translate between.
class SketchEntityRefDto {
  final String sketchId;
  final String entityType;
  final String entityId;

  const SketchEntityRefDto({required this.sketchId, required this.entityType, required this.entityId});

  factory SketchEntityRefDto.fromJson(Map<String, dynamic> json) => SketchEntityRefDto(
        sketchId: json['sketch_id'] as String,
        entityType: json['entity_type'] as String,
        entityId: json['entity_id'] as String,
      );

  Map<String, dynamic> toJson() => {
        'sketch_id': sketchId,
        'entity_type': entityType,
        'entity_id': entityId,
      };
}

/// A line or a point of a 3D sketch ([entityType] is `line` or `point`), by the id of the sketch's feature.
class Sketch3DEntityRefDto {
  final String featureId;
  final String entityType;
  final String entityId;

  const Sketch3DEntityRefDto({required this.featureId, required this.entityType, required this.entityId});

  factory Sketch3DEntityRefDto.fromJson(Map<String, dynamic> json) => Sketch3DEntityRefDto(
        featureId: json['feature_id'] as String,
        entityType: json['entity_type'] as String,
        entityId: json['entity_id'] as String,
      );

  Map<String, dynamic> toJson() => {'feature_id': featureId, 'entity_type': entityType, 'entity_id': entityId};
}

/// Gap (a): the wire counterpart to the backend's `SketchOrEdgeRefSchema` -
/// one segment of a Sweep/SweptSurface path, exactly one of a Sketch entity
/// ([sketchId]/[entityType]/[entityId], the same flat shape
/// [SketchEntityRefDto] already uses), a Body edge ([edgeRef]), or a Curve
/// feature ([curveFeatureId]) - mirrors the backend's own additive
/// widening (see that schema's own docstring) rather than a Dart union
/// type, so `toJson`/`fromJson` are a direct one-for-one match of its wire
/// shape. Superseded `createSweepFeature`/`updateSweepFeature`'s old
/// `pathCurveFeatureId` bypass parameter (a whole-curve-only convenience
/// that predates 3D-viewport curve-feature picking) - a Curve feature is
/// now just one more [PathRefDto] in the general [FeatureDto.pathRefs]
/// list, chainable with Sketch-entity/edge segments like any other.
class PathRefDto {
  final String? sketchId;
  final String? entityType;
  final String? entityId;
  final SubShapeRefDto? edgeRef;
  final String? curveFeatureId;

  /// A line of a 3D sketch.
  final String? sketch3DFeatureId;
  final String? sketch3DLineId;

  const PathRefDto._({
    this.sketchId,
    this.entityType,
    this.entityId,
    this.edgeRef,
    this.curveFeatureId,
    this.sketch3DFeatureId,
    this.sketch3DLineId,
  });

  factory PathRefDto.sketchEntity({
    required String sketchId,
    required String entityType,
    required String entityId,
  }) =>
      PathRefDto._(sketchId: sketchId, entityType: entityType, entityId: entityId);

  factory PathRefDto.edge(SubShapeRefDto edgeRef) => PathRefDto._(edgeRef: edgeRef);

  factory PathRefDto.curveFeature(String curveFeatureId) => PathRefDto._(curveFeatureId: curveFeatureId);

  factory PathRefDto.sketch3DLine({required String featureId, required String lineId}) =>
      PathRefDto._(sketch3DFeatureId: featureId, sketch3DLineId: lineId);

  factory PathRefDto.fromJson(Map<String, dynamic> json) => PathRefDto._(
        sketchId: json['sketch_id'] as String?,
        entityType: json['entity_type'] as String?,
        entityId: json['entity_id'] as String?,
        edgeRef: json['edge_ref'] == null
            ? null
            : SubShapeRefDto.fromJson(json['edge_ref'] as Map<String, dynamic>),
        curveFeatureId: json['curve_feature_id'] as String?,
        sketch3DFeatureId: json['sketch_3d_feature_id'] as String?,
        sketch3DLineId: json['sketch_3d_line_id'] as String?,
      );

  Map<String, dynamic> toJson() => {
        if (sketchId != null) 'sketch_id': sketchId,
        if (entityType != null) 'entity_type': entityType,
        if (entityId != null) 'entity_id': entityId,
        if (edgeRef != null) 'edge_ref': edgeRef!.toJson(),
        if (curveFeatureId != null) 'curve_feature_id': curveFeatureId,
        if (sketch3DFeatureId != null) 'sketch_3d_feature_id': sketch3DFeatureId,
        if (sketch3DLineId != null) 'sketch_3d_line_id': sketch3DLineId,
      };

  // [SubShapeRefDto] has no `==` of its own (plain data class, compared by
  // field elsewhere in this codebase) - [edgeRef] is compared field-by-field
  // here instead of relying on one, so two independently-constructed
  // [PathRefDto]s naming the same edge (e.g. the same edge tapped twice)
  // still compare equal.
  @override
  bool operator ==(Object other) =>
      other is PathRefDto &&
      other.sketchId == sketchId &&
      other.entityType == entityType &&
      other.entityId == entityId &&
      other.edgeRef?.bodyId == edgeRef?.bodyId &&
      other.edgeRef?.shapeType == edgeRef?.shapeType &&
      other.edgeRef?.index == edgeRef?.index &&
      other.curveFeatureId == curveFeatureId &&
      other.sketch3DFeatureId == sketch3DFeatureId &&
      other.sketch3DLineId == sketch3DLineId;

  @override
  int get hashCode => Object.hash(sketchId, entityType, entityId, edgeRef?.bodyId, edgeRef?.shapeType, edgeRef?.index, curveFeatureId,
      sketch3DFeatureId, sketch3DLineId);
}

/// The wire counterpart to the backend's `LoftSectionSchema` - one cross-
/// section of a `"loft"` Feature: an existing SketchFeature's Profile
/// ([sketchFeatureId]/[profileRefs], same shape [FeatureDto.profileRefs]
/// already uses for Extrude/Revolve/Sweep) plus an optional
/// [referencePoint] (a Point in that same Sketch) used to twist-align this
/// section against the loft's first one - see the backend `LoftSection`'s
/// own docstring.
class LoftSectionDto {
  final String sketchFeatureId;
  final List<SketchEntityRefDto> profileRefs;
  final SketchEntityRefDto? referencePoint;

  /// The backend `LoftSection.alignment_point` - a rigid in-plane
  /// translation target (vertex-to-vertex alignment or a guide-curve rail
  /// - see that field's own docstring), a separate field from
  /// [referencePoint] (that one's rotation-only behaviour is load-bearing
  /// for helical/herringbone gear teeth and must never change meaning).
  final SketchEntityRefDto? alignmentPoint;

  /// The backend `LoftSection.seam_param`: where this section's closed
  /// profile starts, as a 0..1 fraction of its length (null = automatic).
  final double? seamParam;

  /// The backend `LoftSection.reverse`: flips this section's winding direction.
  final bool reverse;

  /// The backend `LoftSection.edge_ref` of a section that lofts from a Body edge instead of a
  /// Sketch. Kept as the raw JSON so such a loft round-trips through an edit untouched; its
  /// [sketchFeatureId] is empty.
  final Map<String, dynamic>? edgeRef;

  const LoftSectionDto({
    required this.sketchFeatureId,
    this.profileRefs = const [],
    this.referencePoint,
    this.alignmentPoint,
    this.seamParam,
    this.reverse = false,
    this.edgeRef,
  });

  /// This section with the editable alignment fields replaced, keeping everything else
  /// ([profileRefs], [referencePoint], [edgeRef]) the panel has no controls for.
  LoftSectionDto withAlignment({
    List<SketchEntityRefDto>? profileRefs,
    required SketchEntityRefDto? alignmentPoint,
    required double? seamParam,
    required bool reverse,
  }) =>
      LoftSectionDto(
        sketchFeatureId: sketchFeatureId,
        profileRefs: profileRefs ?? this.profileRefs,
        referencePoint: referencePoint,
        alignmentPoint: alignmentPoint,
        seamParam: seamParam,
        reverse: reverse,
        edgeRef: edgeRef,
      );

  factory LoftSectionDto.fromJson(Map<String, dynamic> json) => LoftSectionDto(
        sketchFeatureId: json['sketch_feature_id'] as String? ?? '',
        edgeRef: json['edge_ref'] as Map<String, dynamic>?,
        profileRefs: (json['profile_refs'] as List?)
                ?.map((r) => SketchEntityRefDto.fromJson(r as Map<String, dynamic>))
                .toList() ??
            const [],
        referencePoint: json['reference_point'] == null
            ? null
            : SketchEntityRefDto.fromJson(json['reference_point'] as Map<String, dynamic>),
        alignmentPoint: json['alignment_point'] == null
            ? null
            : SketchEntityRefDto.fromJson(json['alignment_point'] as Map<String, dynamic>),
        seamParam: (json['seam_param'] as num?)?.toDouble(),
        reverse: json['reverse'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
        if (sketchFeatureId.isNotEmpty) 'sketch_feature_id': sketchFeatureId,
        if (edgeRef != null) 'edge_ref': edgeRef,
        'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
        if (referencePoint != null) 'reference_point': referencePoint!.toJson(),
        if (alignmentPoint != null) 'alignment_point': alignmentPoint!.toJson(),
        if (seamParam != null) 'seam_param': seamParam,
        if (reverse) 'reverse': true,
      };
}

/// The backend's `LoftSeamHandleSchema`: one closed loft section's profile sampled at equal
/// arc-length fractions from its default start ([points], part frame) plus the seam in force.
/// Dragging a marker to sample k of N means `seamParam = k / N`.
class LoftSeamHandleDto {
  final List<vm.Vector3> points;
  final double seamParam;
  final bool reverse;

  /// True when the seam was chosen automatically rather than set on the section.
  final bool auto;

  const LoftSeamHandleDto({
    required this.points,
    required this.seamParam,
    required this.reverse,
    required this.auto,
  });

  factory LoftSeamHandleDto.fromJson(Map<String, dynamic> json) => LoftSeamHandleDto(
        points: [
          for (final p in json['points'] as List)
            vm.Vector3((p[0] as num).toDouble(), (p[1] as num).toDouble(), (p[2] as num).toDouble()),
        ],
        seamParam: (json['seam_param'] as num).toDouble(),
        reverse: json['reverse'] as bool,
        auto: json['auto'] as bool,
      );
}

/// C4: the wire counterpart to the backend's `PointRefSchema` - exactly one
/// of [vertexRef]/[sketchPointRef] should be supplied (a Body vertex or a
/// Sketch Point), matching the backend `PointRef`'s own "one of two optional
/// fields" convention. Used by THREE_POINTS' `point_refs`, letting a single
/// Feature mix Body vertices and Sketch Points freely.
class PointRefDto {
  final SubShapeRefDto? vertexRef;
  final SketchEntityRefDto? sketchPointRef;

  /// Origin O3a: `"origin"`, the part origin (`docs/origin-scope.md` section 4.2).
  final String? fixedPoint;

  /// A point of a 3D sketch.
  final Sketch3DEntityRefDto? sketch3DRef;

  const PointRefDto({this.vertexRef, this.sketchPointRef, this.fixedPoint, this.sketch3DRef});

  factory PointRefDto.fromJson(Map<String, dynamic> json) => PointRefDto(
        fixedPoint: json['fixed_point'] as String?,
        vertexRef: json['vertex_ref'] == null
            ? null
            : SubShapeRefDto.fromJson(json['vertex_ref'] as Map<String, dynamic>),
        sketchPointRef: json['sketch_point_ref'] == null
            ? null
            : SketchEntityRefDto.fromJson(json['sketch_point_ref'] as Map<String, dynamic>),
        sketch3DRef:
            json['sketch_3d_ref'] == null ? null : Sketch3DEntityRefDto.fromJson(json['sketch_3d_ref'] as Map<String, dynamic>),
      );

  Map<String, dynamic> toJson() => {
        if (vertexRef != null) 'vertex_ref': vertexRef!.toJson(),
        if (sketchPointRef != null) 'sketch_point_ref': sketchPointRef!.toJson(),
        if (fixedPoint != null) 'fixed_point': fixedPoint,
        if (sketch3DRef != null) 'sketch_3d_ref': sketch3DRef!.toJson(),
      };
}

/// Sketch origin (`docs/view-override-edit-alone-sketch-origin-plan.md` Item 3): where a Sketch's local (0, 0) sits - the wire counterpart to the backend's
/// `SketchOriginSchema`. Exactly one of [pointRef] (a Body vertex, or a Sketch Point of an EARLIER Sketch) or [circleCentreRef] (a circular Body edge, whose
/// centre is used). Never sent as "none" (that is `null` / `'auto'` on the request, see [DocumentApiClient.updateSketchOrigin]).
class SketchOriginDto {
  final PointRefDto? pointRef;
  final SubShapeRefDto? circleCentreRef;

  const SketchOriginDto({this.pointRef, this.circleCentreRef});

  factory SketchOriginDto.fromJson(Map<String, dynamic> json) => SketchOriginDto(
        pointRef: json['point_ref'] == null ? null : PointRefDto.fromJson(json['point_ref'] as Map<String, dynamic>),
        circleCentreRef: json['circle_centre_ref'] == null
            ? null
            : SubShapeRefDto.fromJson(json['circle_centre_ref'] as Map<String, dynamic>),
      );

  Map<String, dynamic> toJson() => {
        if (pointRef != null) 'point_ref': pointRef!.toJson(),
        if (circleCentreRef != null) 'circle_centre_ref': circleCentreRef!.toJson(),
      };

  /// The `origin` value that asks the backend for the default for the Sketch's anchor (a face's bottom-left corner as the Sketch is oriented, a disc's centre,
  /// else the plane's own origin), worked out and stored right then.
  static const String auto = 'auto';
}

/// C5: the wire counterpart to the backend's `PlaneRefSchema` - exactly one
/// of [faceRef]/[fixedPlane]/[planeFeatureId] should be supplied (a Body
/// face, a fixed reference plane, or an existing `CreatePlaneFeature`),
/// matching the backend `PlaneRef`'s own "one of three optional fields"
/// convention. Each `CreatePlaneFeature.face_refs` entry (OFFSET_FACE/
/// MIDPLANE/PARALLEL_TO_FACE_THROUGH_VERTEX) is now one of these, not a
/// bare [SubShapeRefDto], so a Plane can be built from another Plane or a
/// fixed reference plane, not just a Body face.
/// A Spring feature's numbers (the backend's `SpringFeatureResponse`): lengths in mm, the mean
/// diameter through the wire centre, each end `"open"` / `"closed"` / `"closed_ground"`; the working
/// pitch, total coils and solid length are worked out by the backend (null if the numbers make no
/// spring).
class SpringDto {
  final PlaneRefDto? planeRef;
  final double meanDiameter;
  final double wireDiameter;
  final double freeLength;
  final double activeCoils;
  final String startEnd;
  final String finishEnd;
  final bool rightHanded;
  final double? activePitch;
  final double? totalCoils;
  final double? solidLength;

  const SpringDto({
    this.planeRef,
    required this.meanDiameter,
    required this.wireDiameter,
    required this.freeLength,
    required this.activeCoils,
    this.startEnd = 'closed_ground',
    this.finishEnd = 'closed_ground',
    this.rightHanded = true,
    this.activePitch,
    this.totalCoils,
    this.solidLength,
  });

  factory SpringDto.fromJson(Map<String, dynamic> json) => SpringDto(
        planeRef: json['plane_ref'] is Map<String, dynamic>
            ? PlaneRefDto.fromJson(json['plane_ref'] as Map<String, dynamic>)
            : null,
        meanDiameter: (json['mean_diameter'] as num).toDouble(),
        wireDiameter: (json['wire_diameter'] as num).toDouble(),
        freeLength: (json['free_length'] as num).toDouble(),
        activeCoils: (json['active_coils'] as num).toDouble(),
        startEnd: json['start_end'] as String? ?? 'closed_ground',
        finishEnd: json['finish_end'] as String? ?? 'closed_ground',
        rightHanded: json['right_handed'] as bool? ?? true,
        activePitch: (json['active_pitch'] as num?)?.toDouble(),
        totalCoils: (json['total_coils'] as num?)?.toDouble(),
        solidLength: (json['solid_length'] as num?)?.toDouble(),
      );

  /// The create / update body (without the plane, which the caller adds).
  Map<String, dynamic> toJson() => {
        'mean_diameter': meanDiameter,
        'wire_diameter': wireDiameter,
        'free_length': freeLength,
        'active_coils': activeCoils,
        'start_end': startEnd,
        'finish_end': finishEnd,
        'right_handed': rightHanded,
      };
}

class PlaneRefDto {
  final SubShapeRefDto? faceRef;
  final String? fixedPlane;
  final String? planeFeatureId;

  const PlaneRefDto({this.faceRef, this.fixedPlane, this.planeFeatureId});

  factory PlaneRefDto.fromJson(Map<String, dynamic> json) => PlaneRefDto(
        faceRef: json['face_ref'] == null
            ? null
            : SubShapeRefDto.fromJson(json['face_ref'] as Map<String, dynamic>),
        fixedPlane: json['fixed_plane'] as String?,
        planeFeatureId: json['plane_feature_id'] as String?,
      );

  Map<String, dynamic> toJson() => {
        if (faceRef != null) 'face_ref': faceRef!.toJson(),
        if (fixedPlane != null) 'fixed_plane': fixedPlane,
        if (planeFeatureId != null) 'plane_feature_id': planeFeatureId,
      };
}

/// Phase 2 surfacing package: the wire counterpart to the backend's
/// `OffsetSourceRefSchema` - exactly one of [faceRef]/[surfaceFeatureId]
/// should be supplied (a Body face, or an existing single-shell surface-
/// producing Feature), matching [PlaneRefDto]'s own "one of N optional
/// fields" convention. Used only by [FeatureDto.offsetSource]/
/// `createOffsetSurfaceFeature`/`updateOffsetSurfaceFeature`.
class OffsetSourceRefDto {
  final SubShapeRefDto? faceRef;
  final String? surfaceFeatureId;

  const OffsetSourceRefDto({this.faceRef, this.surfaceFeatureId});

  factory OffsetSourceRefDto.fromJson(Map<String, dynamic> json) => OffsetSourceRefDto(
        faceRef: json['face_ref'] == null
            ? null
            : SubShapeRefDto.fromJson(json['face_ref'] as Map<String, dynamic>),
        surfaceFeatureId: json['surface_feature_id'] as String?,
      );

  Map<String, dynamic> toJson() => {
        if (faceRef != null) 'face_ref': faceRef!.toJson(),
        if (surfaceFeatureId != null) 'surface_feature_id': surfaceFeatureId,
      };
}

/// The origin (`docs/origin-scope.md` section 4.2, O3a): the wire counterpart to the backend's `AxisRefSchema`, which replaced
/// `PatternDirectionRefSchema` and `PatternAxisRefSchema` (O1) and keeps their keys. Exactly one of [fixedAxis] (an Origin axis, `"x"` /
/// `"y"` / `"z"`, through the part origin), [edgeRef] (a straight Body edge, its line; or a circular one, its axis), [faceRef] (a
/// cylindrical Body face, its axis) or [sketchLineRef] (a Sketch Line). Used for every axis field: Revolve's `axis`, Pattern's directions
/// and axis, Surface's and Move Face's direction, Move Body's rotation axis. A direction-only use (a pattern direction) reads the same
/// reference and ignores where it passes; a circular edge is not a direction.
class AxisRefDto {
  final String? fixedAxis;
  final SubShapeRefDto? edgeRef;
  final SubShapeRefDto? faceRef;
  final SketchEntityRefDto? sketchLineRef;

  /// A line of a 3D sketch.
  final Sketch3DEntityRefDto? sketch3DRef;

  const AxisRefDto({this.fixedAxis, this.edgeRef, this.faceRef, this.sketchLineRef, this.sketch3DRef});

  /// The Origin axis [axis] (`"x"`, `"y"` or `"z"`).
  const AxisRefDto.fixed(String axis) : this(fixedAxis: axis);

  factory AxisRefDto.fromJson(Map<String, dynamic> json) => AxisRefDto(
        fixedAxis: json['fixed_axis'] as String?,
        edgeRef: json['edge_ref'] == null ? null : SubShapeRefDto.fromJson(json['edge_ref'] as Map<String, dynamic>),
        faceRef: json['face_ref'] == null ? null : SubShapeRefDto.fromJson(json['face_ref'] as Map<String, dynamic>),
        sketchLineRef:
            json['sketch_line_ref'] == null ? null : SketchEntityRefDto.fromJson(json['sketch_line_ref'] as Map<String, dynamic>),
        sketch3DRef:
            json['sketch_3d_ref'] == null ? null : Sketch3DEntityRefDto.fromJson(json['sketch_3d_ref'] as Map<String, dynamic>),
      );

  Map<String, dynamic> toJson() => {
        if (fixedAxis != null) 'fixed_axis': fixedAxis,
        if (edgeRef != null) 'edge_ref': edgeRef!.toJson(),
        if (faceRef != null) 'face_ref': faceRef!.toJson(),
        if (sketchLineRef != null) 'sketch_line_ref': sketchLineRef!.toJson(),
        if (sketch3DRef != null) 'sketch_3d_ref': sketch3DRef!.toJson(),
      };
}

/// A Feature in a Part's history - a SketchFeature, an ExtrudeFeature, or
/// (C2) a CreatePlaneFeature, distinguished by [type] (the same
/// discriminator the backend's `FeatureResponse` union uses). [sketchId] is
/// only present on a `"sketch"` Feature (as is, since C3, [planeFeatureId]);
/// [sketchFeatureId]/[extrudeType]/[startDistance]/[endDistance] only on an
/// `"extrude"` one; [planeType]/[faceRefs]/[offset]/[lineRef]/[pointRef]/
/// [origin]/[normal]/[xAxis]/[yAxis] only on a `"create_plane"` one - kept
/// as one DTO (rather than three separate classes) since most call sites
/// (the Feature tree, the long-press menu) only care about [id]/[type]/
/// [locked] regardless of which kind a row is.
/// Pattern/Mirror scoping's Phase 5 (`docs/pattern-mirror-scope.md`
/// §2.10/§4): whether a Mirror/Pattern Feature's realized instances stay
/// independent Bodies or get fused together into one - shared by both
/// [MirrorPanel] and [PatternPanel] (unlike [RevolveMode]/[PatternMode],
/// which each pick between two entirely different field groups, this is a
/// simple two-way toggle both Feature types share verbatim, so it lives
/// here rather than being duplicated per-panel). Mirrors [PatternMode]'s
/// own `apiValue`/`fromApiValue` str-enum convention, matching the
/// backend's `MergeMode` string values exactly.
enum MergeMode {
  keepSeparate,
  fuseIntoOne;

  String get apiValue => switch (this) {
        MergeMode.keepSeparate => 'keep_separate',
        MergeMode.fuseIntoOne => 'fuse_into_one',
      };

  static MergeMode fromApiValue(String value) =>
      MergeMode.values.firstWhere((m) => m.apiValue == value, orElse: () => MergeMode.keepSeparate);
}

/// How each Circular Pattern instance is oriented as it orbits the axis -
/// mirrors the backend's `PatternOrientationMode` string values exactly.
/// [rotateWithPattern] (the default) rigidly rotates each copy with the
/// pattern; [maintainOrientation] only moves each copy (no spin);
/// [radialToAxis] keeps each copy facing the axis the way the seed does,
/// which the backend computes with the same rigid rotation as
/// [rotateWithPattern] (a label-only distinction - see the backend's
/// `app.document.pattern._circular_instances`).
enum PatternOrientationMode {
  rotateWithPattern,
  maintainOrientation,
  radialToAxis;

  String get apiValue => switch (this) {
        PatternOrientationMode.rotateWithPattern => 'rotate_with_pattern',
        PatternOrientationMode.maintainOrientation => 'maintain_orientation',
        PatternOrientationMode.radialToAxis => 'radial_to_axis',
      };

  static PatternOrientationMode fromApiValue(String value) => PatternOrientationMode.values
      .firstWhere((m) => m.apiValue == value, orElse: () => PatternOrientationMode.rotateWithPattern);
}

/// Boolean family, Subtract/Common: which OCCT boolean call a
/// `"boolean"` Feature uses (the backend's `BooleanOperation`) - mirrors
/// [MergeMode]/[PatternMode]'s own `apiValue`/`fromApiValue` str-enum
/// convention, matching the backend's string values exactly.
enum BooleanOperation {
  subtract,
  common;

  String get apiValue => switch (this) {
        BooleanOperation.subtract => 'subtract',
        BooleanOperation.common => 'common',
      };

  static BooleanOperation fromApiValue(String value) =>
      BooleanOperation.values.firstWhere((o) => o.apiValue == value, orElse: () => BooleanOperation.subtract);
}

/// Pattern/Mirror scoping's Phase 9 (`docs/pattern-mirror-scope.md` §2.12/§4):
/// which of a Feature's own two mutually-exclusive seed fields a long-press
/// "Pattern"/"Mirror" entry currently seeds through - [body] sends the
/// long-pressed Feature's id via `source_feature_ids` (patterns/mirrors the
/// Bodies it produces), [feature] sends it via `tool_feature_id` (repeats/
/// reflects its own Cut/Boss effect into its own shared target instead).
/// Shared by [PatternPanel.seedKind]/[MirrorPanel.seedKind] - a simple
/// two-way toggle both panels show verbatim, the same "not worth
/// duplicating per panel" reasoning [MergeMode] above already established.
enum PatternMirrorSeedKind { body, feature }

/// "8 members: 4 x SHS 40x40x3 (S275J2H Steel), ...; 21.5 kg", from a fabrication feature as the server sends it.
String _summariseFabrication(Map<String, dynamic> json) {
  final members = [for (final m in (json['members'] as List?) ?? const []) m as Map<String, dynamic>];
  final sections = {
    for (final s in ((json['state'] as Map<String, dynamic>?)?['sections'] as List?) ?? const [])
      (s as Map<String, dynamic>)['key'] as String:
          '${(s['section'] as Map)['name']}${s['material'] == null ? '' : ' (${(s['material'] as Map)['name']})'}',
  };
  final counts = <String, int>{};
  for (final m in members) {
    final section = sections[m['section']] ?? '?';
    counts[section] = (counts[section] ?? 0) + 1;
  }
  final masses = [for (final m in members) m['mass_kg'] as num?];
  final mass = members.isEmpty || masses.contains(null)
      ? 'mass not known'
      : '${masses.fold<double>(0, (sum, m) => sum + m!).toStringAsFixed(1)} kg';
  final of = [for (final MapEntry(key: name, value: count) in counts.entries) '$count x $name'].join(', ');
  return '${members.length} member${members.length == 1 ? '' : 's'}${of.isEmpty ? '' : ': $of'}; $mass';
}

class FeatureDto {
  final String type;
  final String id;
  final bool locked;
  final String? sketchId;
  final String? sketchFeatureId;
  final String? extrudeType;

  final double? startDistance;
  final double? endDistance;

  /// F-3: only on the create response of a STEP / IGES `"import"` Feature - whether the shape came in as a real solid
  /// (`false`: surfaces or an open sewn shell, so no volume or booleans). Null everywhere else.
  final bool? solid;

  /// C3: only present on a `"sketch"` Feature - the id of the
  /// CreatePlaneFeature this Sketch is anchored to, or null when it lives on
  /// one of the three fixed reference planes instead (the common case).
  final String? planeFeatureId;

  /// Prompt A4: only present on an `"extrude"` Feature - which existing
  /// Bodies (by id) this one combines with, per A1's `target_body_ids`.
  /// Defaults to `[]` (matching the backend's `ExtrudeFeatureResponse`
  /// default) rather than being nullable, since it's always present on an
  /// extrude Feature and simply meaningless (never read) on a sketch one.
  final List<String> targetBodyIds;

  /// B1: what this Feature contributes - `"body"`/`"plane"`/`"surface"`/
  /// `"sketch"`/`"none"` (see backend `app.document.models.Produces`) -
  /// used by B3's feature-tree grouping (`groupFeaturesByProduces`). Kept as
  /// the raw backend string (like [type]/[extrudeType] already are) rather
  /// than a Dart enum, matching this DTO's existing convention. Defaults to
  /// `"none"` for any fixture/fake response built before B1 that omits the
  /// key entirely.
  final String produces;

  /// C2/C3: `"offset_face"`, `"normal_to_line_at_point"`, or (C3)
  /// `"midplane"` - only present on a `"create_plane"` Feature.
  final String? planeType;

  /// C2/C3/C5: `"offset_face"` has exactly one entry, `"midplane"` (C3) has
  /// exactly two, `"normal_to_line_at_point"` has none - see the backend's
  /// `CreatePlaneFeature.face_refs` (C3 generalized the old singular
  /// `face_ref` into this list so MIDPLANE could reuse the same field; C5
  /// generalized each entry from a bare [SubShapeRefDto] to a [PlaneRefDto]
  /// so it can name a Body face, a fixed reference plane, or an existing
  /// Plane).
  final List<PlaneRefDto> faceRefs;
  final double? offset;
  final SketchEntityRefDto? lineRef;
  final SketchEntityRefDto? pointRef;

  /// C4: only present on a `"create_plane"` Feature whose [planeType] is
  /// `"normal_to_edge_through_vertex"` ([edgeRef] + [vertexRef]) or
  /// `"parallel_to_face_through_vertex"` ([faceRefs] one entry + [vertexRef]).
  final SubShapeRefDto? edgeRef;
  final SubShapeRefDto? vertexRef;

  /// C4: only present (with exactly three entries) on a `"create_plane"`
  /// Feature whose [planeType] is `"three_points"`.
  final List<PointRefDto> pointRefs;

  /// A `"create_plane"` Feature whose [planeType] is `"square_to_line"`: the line it is square to, and exactly one of [through], [atFraction]
  /// (0 to 1, by length) or [atDistance] (mm), counted from the line's other end with [fromEnd].
  final PathRefDto? along;
  final PointRefDto? through;
  final double? atFraction;
  final double? atDistance;
  final bool fromEnd;

  /// Of a `"square_to_line"` plane as it is now: the line's length, and where on it the plane is, counted as [fromEnd] says (below 0 or above
  /// the length for a point beside the ends of a straight line). Null while the plane cannot be found.
  final double? lineLength;
  final double? fractionInUse;
  final double? distanceInUse;

  /// A `"create_plane"` Feature whose [planeType] is `"normal_to_curve_feature_at_parameter"`.
  final String? curveFeatureId;
  final double? curveParameter;

  /// C2: the resolved world-space plane geometry (see the backend's
  /// `ResolvedPlane`) - `[x, y, z]` triples, null whenever the backend
  /// couldn't currently resolve this Plane (e.g. its reference went stale -
  /// see `CreatePlaneFeatureResponse`'s own doc comment), never both-or-
  /// neither with the other (always both null or both non-null together).
  final List<double>? origin;
  final List<double>? normal;

  /// Sketch origin: only on a `"sketch"` Feature. The backend's `origin` key is a list for a Plane (the resolved world origin, [origin] above) and an object for a
  /// Sketch, so it is read into this field instead when it is an object. Null = the anchor plane's own origin (every Sketch before this existed).
  final SketchOriginDto? sketchOrigin;

  /// Sketch origin: where [sketchOrigin] is in the world (mm, already projected onto the Sketch's plane), from the backend's `resolved_origin`. Null for a Sketch with
  /// no origin, for a lost one (the backend fell back to the plane's origin), and from an older backend that sends neither key.
  final List<double>? resolvedSketchOrigin;

  /// Sketch alignment (item 2 of the 2026-11-11 feedback): the straight Body edge or Sketch Line whose direction is this Sketch's +X axis (null: the plane's own axes),
  /// and the Sketch's whole resolved frame in world coordinates (the exact vectors the backend builds the Sketch with: `frameOrigin + u * xAxis + v * yAxis`, flip and
  /// turns and origin included; a flipped Sketch's frame is left-handed). [alignedSketchXAxis] / [alignedSketchYAxis] are the anchor plane's axes after the alignment
  /// but BEFORE flip / turns, which is what the orientation step starts from.
  final PathRefDto? sketchXAxisRef;
  final List<double>? resolvedSketchFrameOrigin;
  final List<double>? resolvedSketchXAxis;
  final List<double>? resolvedSketchYAxis;
  final List<double>? resolvedSketchNormal;
  final List<double>? alignedSketchXAxis;
  final List<double>? alignedSketchYAxis;

  /// C3: the plane's own in-plane basis (see the backend's `ResolvedPlane.
  /// x_axis`/`y_axis`) - the exact orientation a Sketch anchored to this
  /// Plane embeds its local (x, y) geometry through, and what the viewport
  /// uses to orient the rendered quad consistently with that embedding.
  /// Null exactly when [origin]/[normal] are.
  final List<double>? xAxis;
  final List<double>? yAxis;

  /// `create_plane` only: how large it is drawn, `[min_x, min_y, max_x, max_y]` in mm along [xAxis] and [yAxis] from [origin]. Null from a
  /// server without `plane.extent`.
  final List<double>? extent;

  /// Prompt D: only present on a `"fillet"` Feature - which Body edges it
  /// rounds (the backend's `FilletFeature.edge_refs`). A plain list of
  /// [SubShapeRefDto], never a [PlaneRefDto] - a Fillet only ever
  /// references Body edges, never a plane-like thing.
  final List<SubShapeRefDto> edgeRefs;

  /// Prompt D: only present on a `"fillet"` Feature - the shared radius
  /// applied to every one of [edgeRefs].
  final double? radius;

  /// Prompt E: only present on a `"chamfer"` Feature - the shared distance
  /// applied to every one of [edgeRefs]. A Chamfer reuses [edgeRefs] itself
  /// (never its own separate field) since a Feature is only ever one type
  /// at a time - mirrors how [radius]/[distance] are the only two fields
  /// that actually differ between Fillet's and Chamfer's wire shape.
  final double? distance;

  /// Feature 3: only meaningful on a `"chamfer"` Feature - sparse per-edge
  /// angle/flip overrides keyed by index into [edgeRefs]. Empty for a plain
  /// symmetric chamfer (and for every other Feature type).
  final Map<int, ChamferEdgeOptionsDto> edgeOptions;

  /// Prompt F: only on a `"revolve"` / `"revolve_surface"` Feature whose axis
  /// is a Sketch Line: that Line (from [axis]). Null for an axis of another kind (O3a): read [axis].
  final SketchEntityRefDto? axisRef;

  /// Prompt F: only present on a `"revolve"` Feature - the sweep angle in
  /// degrees, `(0, 360]`.
  final double? angle;

  /// Prompt F: only present on a `"revolve"` Feature - `"boss"`/`"cut"`,
  /// the same string convention [extrudeType] already uses (Boss/Cut parity
  /// with Extrude is this Feature's own resolved design decision).
  final String? mode;

  /// Prompt G: present on `"extrude"`/`"revolve"`/`"sweep"` Features - which
  /// outer profile(s) of the backing Sketch to use, each anchored by a
  /// Line/Circle entity known to belong to it. Empty (the default) means
  /// every outer profile currently detected, matching the backend's own
  /// `ExtrudeFeature.profile_refs`/`RevolveFeature.profile_refs`/
  /// `SweepFeature.profile_refs` default.
  final List<SketchEntityRefDto> profileRefs;

  /// Only present on a `"sweep"`/`"swept_surface"` Feature - the *ordered*
  /// list of path segments the Profile is swept along, each independently
  /// naming a Sketch entity, a Body edge, or a Curve feature (confirmed
  /// decision - see the backend's `SweepFeature` docstring, generalized by
  /// gap (a) from the original Sketch-Line-only design to mixed segments).
  /// Order matters (it is the path's own traversal order); unlike [axisRef]
  /// this is a list, since a Sweep's path can bend across multiple segments
  /// rather than being a single straight reference.
  final List<PathRefDto> pathRefs;

  /// Only present on a `"loft"` Feature - the 2+ ordered cross-sections it
  /// lofts between (each its own [LoftSectionDto], the backend's
  /// `LoftFeature.sections`).
  final List<LoftSectionDto> sections;

  /// Only present on a `"loft"` Feature - `ThruSections`' own ruled-vs-
  /// smooth surface mode (the backend `LoftFeature.ruled`); makes no
  /// measurable difference for exactly 2 sections, only relevant once 3+
  /// are involved.
  final bool ruled;

  /// On a `"loft"` Feature, only when it's a thin/sheet Loft (open-chain or
  /// closed-profile - see [thinFromClosedProfile]) rather than a solid Loft
  /// between closed Profiles - the signed thickness the lofted shell is
  /// thickened by (`null` is the original closed-profile solid Loft,
  /// completely unchanged). On an `"extrude"` Feature, the signed thin-wall
  /// thickness (`ExtrudeFeature.thickness`; `null` is the ordinary solid
  /// prism, unchanged) - the same field name/sign convention reused
  /// verbatim across both Feature types.
  final double? thickness;

  /// Only present on an `"extrude"` Feature with [thickness] set - which
  /// side of the sketched wire the thin wall grows on
  /// (`ExtrudeFeature.thickness_direction`): `'outward'`, `'inward'`, or
  /// `'symmetric'` (from the middle). Defaults to `'outward'`, matching
  /// the backend's own default (and this feature's pre-existing behavior
  /// for a positive [thickness], before this field existed).
  final String thicknessDirection;

  /// Only on an `"extrude"` Feature (`docs/extrude-worker-briefs.md`, "Agreed between sessions"): where it ends (`"distance"`,
  /// `"through_all"`, `"up_to_face"`), which way (`"positive"`, `"negative"`, `"both"`) and the face or plane it stops at. Its direction is
  /// [directionRef].
  final String endType;
  final String endSide;
  final PlaneRefDto? endRef;

  /// Feature 5: only present on an `"extrude"` Feature - the draft angle in
  /// degrees (`ExtrudeFeature.draft_angle`; `null` is the ordinary
  /// straight-walled prism). The neutral plane is always the sketch plane.
  final double? draftAngle;

  /// Meaningful only when [draftAngle] is set: `true` (default, matching
  /// the backend's) tapers outward - wider away from the sketch plane -
  /// `false` inward.
  final bool draftOutward;

  /// Only present on a `"loft"` Feature - `true` when a thin Loft
  /// ([thickness] set) sources its sections as closed profiles (a hollow
  /// tube, open at both ends) instead of open chains - see
  /// `LoftFeature.thin_from_closed_profile`.
  final bool? thinFromClosedProfile;

  /// Only present on a `"loft"` / `"loft_surface"` Feature - the backend `guide_curves`: any number
  /// of guides, each an ordered, possibly cross-Sketch Line/Arc/Ellipse/Spline chain (same shape as
  /// [pathRefs]) that shapes the loft surface. Empty (the default) means no guides.
  final List<List<PathRefDto>> guideCurves;

  /// Sketcher-roadmap Phase 4.3 v1: only meaningful on a `"sketch"`
  /// Feature - true whenever at least one of its Sketch's external Body-
  /// vertex references no longer resolves (see the backend's
  /// `SketchFeatureResponse.has_lost_reference`'s own doc comment).
  /// Defaults to `false`, matching the backend's own default for a Sketch
  /// with no external references, or any Feature type that predates this
  /// field entirely.
  final bool hasLostReference;

  /// Reference-identity overhaul (`docs/reference-identity-design.md`): only meaningful on a `"sketch"` Feature - the Point ids of its external
  /// references that are lost (not found, consumed upstream, or ambiguous - never silently rebound), bound but potentially moved (the reference was
  /// followed on weaker evidence), and re-followed automatically (informational), plus a short reason per flagged id. All empty for a Sketch whose
  /// references are healthy, and for a backend that predates the fields.
  final List<String> lostReferencePointIds;
  final List<String> movedReferencePointIds;
  final List<String> followedReferencePointIds;
  final Map<String, String> referenceReasons;

  /// The same, for every OTHER Feature type that holds sub-shape references (a Fillet's / Chamfer's edges, the face a Plane sits on, a Pattern's direction edge,
  /// a Shell's faces, ...): paths of the references inside the Feature (`edge_refs[0]`, `face_refs[0].face_ref`, ...) that are lost (not found, or found only
  /// ambiguously - never silently rebound), bound on weaker evidence, or re-followed at a new index. [referenceReasons] covers both kinds of Feature.
  final List<String> lostReferences;
  final List<String> movedReferences;
  final List<String> followedReferences;

  /// Whether this Feature should carry a (milder than lost) "reference may have moved" warning - see [movedReferencePointIds] / [movedReferences].
  bool get hasMovedReference => movedReferencePointIds.isNotEmpty || movedReferences.isNotEmpty;

  /// Pattern/Mirror scoping's Phase 1/6 - present on both `"mirror"` and
  /// `"pattern"` Features: which Body/Bodies (by id) are being reflected/
  /// repeated (the backend's `MirrorFeature`/`PatternFeature.source_
  /// body_ids` - 1+ entries as of Phase 1's own multi-body revision for
  /// Mirror and Phase 6's for Pattern - see `docs/pattern-mirror-scope.md`).
  final List<String> sourceBodyIds;

  /// Pattern/Mirror scoping's Phase 6 - present on both `"mirror"` and
  /// `"pattern"` Features: Feature-tree entries (by Feature id) named as
  /// additional sources, resolved server-side to their current output
  /// Body/Bodies and combined with [sourceBodyIds] (the backend's
  /// `MirrorFeature`/`PatternFeature.source_feature_ids`).
  final List<String> sourceFeatureIds;

  /// Pattern/Mirror scoping's Phase 1 - only present on a `"mirror"`
  /// Feature: the plane it's mirrored across (a Body face, a fixed
  /// reference plane, or an existing Plane - reuses [PlaneRefDto] verbatim,
  /// the same type `faceRefs` entries already use).
  final PlaneRefDto? mirrorPlane;

  /// Pattern/Mirror scoping's Phase 2 - only present on a `"pattern"`
  /// Feature: the first (required) repeat direction (a straight Body edge,
  /// a straight Sketch Line, or a fixed world axis - see
  /// [AxisRefDto]), how many instances ([count1]) [spacing1]
  /// apart, optionally flipped ([reverse1]).
  final AxisRefDto? direction1;
  final int? count1;
  final double? spacing1;
  final bool reverse1;

  /// Pattern/Mirror scoping's Phase 2 - only present (and only meaningful
  /// when [count2] > 1 - see the backend's `PatternFeature` docstring) on a
  /// `"pattern"` Feature: the optional second repeat direction for a 2D
  /// grid pattern, same shape as [direction1]/[count1]/[spacing1]/
  /// [reverse1].
  final AxisRefDto? direction2;
  final int count2;
  final double spacing2;
  final bool reverse2;

  /// Pattern/Mirror scoping's Phase 4 - only present on a `"pattern"`
  /// Feature: `"rectangular"` (the default) or `"circular"` - which of
  /// [direction1]/[direction2] (Rectangular) vs. [axis]/[countAngular]/
  /// [angleTotal]/[reverseAngular] (Circular) actually applies. Never
  /// revised by an edit (see the backend's `PatternFeatureUpdate` docstring
  /// - switching modes is a delete+recreate).
  final String? patternType;

  /// Pattern/Mirror scoping's Phase 4 - only present (and only meaningful
  /// when [patternType] is `"circular"`) on a `"pattern"` Feature: the axis
  /// to rotate around (see [AxisRefDto]). O3a: also a `"revolve"` /
  /// `"revolve_surface"` Feature's `axis` (the same wire key and type).
  final AxisRefDto? axis;
  final int countAngular;
  final double angleTotal;
  final bool reverseAngular;

  /// Only present on a Circular `"pattern"` Feature: the backend's
  /// `orientation_mode` string (see [PatternOrientationMode]).
  final String orientationMode;

  /// Pattern/Mirror scoping's Phase 3 - only present on a `"pattern"`
  /// Feature: linear indices (Rectangular's own `i * count_2 + j`, or
  /// Circular's own angular-step `i`) of instances suppressed rather than
  /// created - index `0` (the untouched seed) can never appear here.
  final List<int> skipIndices;

  /// Pattern/Mirror scoping's Phase 5 - present on both `"mirror"` and
  /// `"pattern"` Features: `"keep_separate"` (the default - every realized
  /// instance registers as its own Body) or `"fuse_into_one"` (every
  /// realized instance plus the original source Body/Bodies fused
  /// together via `BRepAlgoAPI_Fuse` - see the backend's `MergeMode`).
  /// Kept as the raw backend string here (like [mode]/[patternType]
  /// already are) - see [MergeMode] for the parsed Dart enum the panels
  /// themselves use.
  final String merge;

  /// Pattern/Mirror scoping's Phase 8 (`docs/pattern-mirror-scope.md`
  /// §2.11/§4) - present on both `"mirror"` and `"pattern"` Features: a
  /// third, mutually-exclusive seed-picking mode naming an upstream
  /// Extrude/Revolve/Sweep Cut/Boss-into-target Feature instead of
  /// [sourceBodyIds]/[sourceFeatureIds]. Null for every ordinary Body-
  /// seeded Mirror/Pattern (the overwhelmingly common case) and for any
  /// Feature persisted before this field existed.
  final String? toolFeatureId;

  /// A Pattern's tool Features, all of them (the first is also [toolFeatureId]): several Cut / Boss-into-target Features patterned together. Empty for
  /// everything else and for an older backend, which only knows [toolFeatureId].
  final List<String> toolFeatureIds;

  /// Non-blocking, from `LoftFeatureResponse.warnings`/`GearChainFeature
  /// Response.warnings`/`GearFeatureResponse.warnings` - a requested option
  /// (root fillet, a self-intersecting section, ...) that was silently
  /// honoured-in-name-only. Empty for every other Feature type, and for any
  /// Feature persisted before its own type gained a `warnings` field.
  final List<String> warnings;

  /// Present on a `"surface"` Feature - which direction it extrudes
  /// [sketchFeatureId]'s wire along (a Body edge, a Sketch Line, or a fixed
  /// world axis - reuses [AxisRefDto] verbatim, same type
  /// [direction1]/[direction2] already use). Null (the default) extrudes
  /// normal to the backing Sketch's own host plane, matching an `"extrude"`
  /// Feature's own implicit direction. Also reused, unchanged, on a
  /// `"move_face"` Feature using its direction-of-edge mode (paired with
  /// [directionDistance] below) - both wire keys (`direction_ref`) are
  /// identical, and a [FeatureDto] instance is only ever one Feature type
  /// at a time, so no separate field is needed.
  final AxisRefDto? directionRef;

  /// Direct Editing family, fifth entry - only present on a `"move_face"`
  /// Feature using its direction-of-edge mode: the signed distance to move
  /// along [directionRef]'s own direction - the sign is this mode's own
  /// "Flip direction" control (mirrors Extrude's flip-via-sign convention,
  /// not a separate boolean field - see `MoveFaceFeature.direction_ref`'s
  /// own backend docstring).
  final double? directionDistance;

  /// Boolean family, first entry - only present on a `"merge"` Feature:
  /// which Bodies (2+ ids, the backend's `MergeFeature.body_ids`) are fused
  /// together into a single Body. Symmetric, no target/tool distinction -
  /// unlike [sourceBodyIds]/[targetBodyIds], every entry here is always
  /// consumed into the result.
  final List<String> bodyIds;

  /// Boolean family, Subtract/Common - only present on a `"boolean"`
  /// Feature: `"subtract"`/`"common"` (the backend's `BooleanOperation`),
  /// same raw-string convention [mode]/[patternType] already use - see
  /// [BooleanOperation] for the parsed Dart enum the panels themselves use.
  final String? operation;

  /// Curve features: `"helix"` or `"intersection"` - only present on a
  /// `"curve"` Feature (the backend's `CurveType`). Read for the feature-
  /// tree label ([featureDisplayName]) so a Helix and an Intersection curve
  /// don't both show up as an undifferentiated "Curve".
  final String? curveType;

  /// Helix only (a `"curve"` Feature with [curveType] `"helix"`; [radius] holds its start radius): the
  /// end radius when tapered (null: constant), its `{pitch, turns}` segments and its hand - what the
  /// Helix edit panel opens with.
  final double? helixEndRadius;
  final List<({double pitch, double turns})> helixSegments;
  final bool helixRightHanded;
  final PlaneRefDto? helixAxisRef;

  /// Intersection curve only: the two Sketch features it intersects.
  final String? curveSketchFeatureIdA;
  final String? curveSketchFeatureIdB;

  /// Variable-pitch Helix: its pitch at axial distances from the start (`{at, pitch}`, the backend's
  /// `pitch_points`), empty when its pitch is [helixSegments] instead.
  final List<({double at, double pitch})> helixPitchPoints;

  /// Only on a `"spring"` Feature: its numbers and what they work out to.
  final SpringDto? spring;

  /// Only on a `"sketch_3d"` Feature: its points, lines and all else the server says about it. Its warnings are in [warnings] too, in words.
  final Sketch3DAnswer? sketch3D;

  /// For a `fabrication`: all of it, as its own calls answer it.
  final FabricationAnswer? fabrication;

  /// Only on a `"fabrication"` Feature: its members by section, and their mass, in words (for the AI's summary of the Part).
  final String? fabricationSummary;

  /// Boolean family, Subtract/Common - only present on a `"boolean"`
  /// Feature: which Bodies (1+ ids, the backend's `BooleanFeature.tool_
  /// body_ids`) are folded into/against [targetBodyIds] (also 1+ entries
  /// on this Feature type, disjoint from these) via [operation]. Unlike
  /// [bodyIds]'s symmetric Merge, this Feature has a real target/tool
  /// distinction.
  final List<String> toolBodyIds;

  /// Boolean family, Subtract/Common - only present on a `"boolean"`
  /// Feature: whether [toolBodyIds] are deleted after the operation
  /// (`true`, the default - matches the backend's own `BooleanFeature.
  /// consume_tool_bodies` default) or left registered and untouched
  /// (`false`).
  final bool consumeToolBodies;

  /// Boolean family, fourth/last entry - only present on a `"split"`
  /// Feature: the single Body (the backend's `SplitFeature.target_body_id`)
  /// divided into two independent pieces, `target_body_id#0`/`#1` in the
  /// mesh response afterward.
  final String? targetBodyId;

  /// Boolean family, fourth/last entry - only present on a `"split"`
  /// Feature, and only when its `tool` is a Plane: the cutting plane (a
  /// Body face, a fixed reference plane, or an existing Plane - reuses
  /// [PlaneRefDto] verbatim, same type [mirrorPlane]/[faceRefs] entries
  /// already use). Mutually exclusive with [toolSurfaceFeatureId] - the
  /// backend's own `SplitToolRef` has exactly one of the two set, flattened
  /// here onto [FeatureDto] directly (from the wire's nested `tool` object)
  /// rather than a separate DTO, matching every other Feature-type-specific
  /// field on this class.
  final PlaneRefDto? toolPlaneRef;

  /// Boolean family, fourth/last entry - only present on a `"split"`
  /// Feature, and only when its `tool` is an existing Surface: that
  /// SurfaceFeature's own id. Mutually exclusive with [toolPlaneRef].
  final String? toolSurfaceFeatureId;

  /// Boolean family, fourth/last entry - only present on a `"split"`
  /// Feature, and only when its `tool` is a raw Sketch line/curve entity
  /// (no backing SurfaceFeature at all): the picked Line/Arc/EllipseArc/
  /// Spline itself. Mutually exclusive with [toolPlaneRef]/
  /// [toolSurfaceFeatureId] - the guided flow's own replacement for what
  /// used to be an inline "New Surface" mini-step (see `PartScreen`'s own
  /// Split state-field section header comment).
  final SketchEntityRefDto? toolSketchLineRef;

  /// Direct Editing family - only present on a `"scale_body"` Feature (and,
  /// once it exists, `"move_body"`): the single Body (the backend's
  /// `ScaleBodyFeature.body_id`) this Feature modifies in place. A bare
  /// `String`, not a list - unlike [bodyIds]/[targetBodyIds]/[toolBodyIds],
  /// every Direct Editing "whole body" Feature so far names exactly one.
  final String? bodyId;

  /// Direct Editing family, second entry - only present on a `"scale_body"`
  /// Feature: the uniform scale factor applied to [bodyId] about its own
  /// current bounding-box centre (v1 scope - see `docs/direct-editing-
  /// scope.md`).
  final double? factor;

  /// Direct Editing family, third entry ("Move/Copy Body") - only present
  /// on a `"move_body"` Feature: the world-space translation applied to
  /// [bodyId], as a `[dx, dy, dz]` triple. Also reused, unchanged, on a
  /// `"move_face"` Feature using its delta mode (both wire keys are
  /// literally `delta`, and a [FeatureDto] instance is only ever one
  /// Feature type at a time, so no separate field is needed).
  final List<double>? delta;

  /// Direct Editing family, third entry - only present on a `"move_body"`
  /// Feature: `false` (default) modifies [bodyId] in place, `true` mints a
  /// brand-new Body instead. Named distinctly from [consumeToolBodies] -
  /// same "false vs true" shape, different Feature type and meaning.
  final bool? moveBodyCopy;

  /// Direct Editing family, third entry - only present on a `"move_body"`
  /// Feature: the axis rotated around (a Body edge, a cylindrical Body
  /// face, or a Sketch Line - reuses [AxisRefDto] verbatim, same
  /// type [axis] already uses for Circular Pattern). Null means no
  /// rotation - translate-only is the common case. Named distinctly from
  /// [axis] - that field's wire key is `axis` (Pattern's own), this one's
  /// is `rotation_axis`, an unrelated Feature type and wire key.
  final AxisRefDto? rotationAxis;

  /// Direct Editing family, third entry - only present on a `"move_body"`
  /// Feature: the sweep angle in degrees rotated around [rotationAxis].
  /// Meaningless (defaults to `0.0`) while [rotationAxis] is null.
  final double? rotationAngleDegrees;

  /// Direct Editing family, fourth/fifth entries - only present on a
  /// `"delete_face"` or `"move_face"` Feature: every Body face this
  /// Feature targets (1+, V2 - see `docs/direct-editing-scope.md`). A
  /// plain [List<SubShapeRefDto>], not [PlaneRefDto]s - a Direct Editing
  /// face reference is always a real Body face, never a fixed plane or
  /// another Plane Feature, unlike [faceRefs] itself (`CreatePlaneFeature`'s
  /// own field - an unrelated Feature type, different DTO type, same wire
  /// key `face_refs`, hence this field's own distinct Dart name).
  final List<SubShapeRefDto> directEditFaceRefs;

  /// Shell: only present on a `"shell"` Feature - the faces of [bodyId]
  /// opened up by the Shell (the backend `ShellFeature.faces_to_remove`).
  /// The Shell's own wall thickness/side reuse [thickness]/
  /// [thicknessDirection] verbatim (identical wire keys, same "no separate
  /// field needed" reasoning [radius]/[distance] already share), and its
  /// target Body reuses [bodyId].
  final List<SubShapeRefDto> facesToRemove;

  /// Direct Editing family, fifth entry - only present on a `"move_face"`
  /// Feature using its offset-along-normal mode - exactly one of this,
  /// [delta], or [directionRef]+[directionDistance] is set on any given
  /// `"move_face"` Feature (mirrors the backend's own "exactly one of
  /// three modes" `MoveFaceFeature` convention). Named distinctly from
  /// [offset] - that field is
  /// `CreatePlaneFeature`'s own OFFSET_FACE distance, an unrelated Feature
  /// type and wire key (`offset`, not `offset_distance`).
  final double? offsetDistance;

  /// Phase 2 surfacing package - only present on a `"thicken"` Feature: the
  /// existing surface-producing Feature it thickens into a solid Body (the
  /// backend `ThickenFeature.surface_feature_id` - bare Feature id, same
  /// convention [toolSurfaceFeatureId] already establishes). This Feature's
  /// own signed thickness reuses [thickness] verbatim (identical wire key,
  /// and a [FeatureDto] instance is only ever one Feature type at a time -
  /// same "no separate field needed" reasoning [delta]/[directionRef]
  /// already document).
  final String? surfaceFeatureId;

  /// Phase 2 surfacing package - only present on a `"knit_surface"` or
  /// `"solid_from_surfaces"` Feature: the 2+ existing surface-producing
  /// Features (bare ids) being sewn together (the backend `KnitSurface
  /// Feature`/`SolidFromSurfacesFeature.surface_feature_ids`).
  final List<String> surfaceFeatureIds;

  /// Phase 2 surfacing package - only present on an `"offset_surface"`
  /// Feature: the single Body face or existing surface-producing Feature
  /// being offset (the backend `OffsetSurfaceFeature.source` -
  /// [OffsetSourceRefDto]'s own "exactly one of two" convention). This
  /// Feature's own signed offset distance reuses [distance] verbatim
  /// (identical wire key, same "no separate field needed" reasoning
  /// [radius]/[distance] already share between Fillet/Chamfer).
  final OffsetSourceRefDto? offsetSource;

  /// Only on a `"wrap"` Feature (`docs/wrap-worker-briefs.md`, "Agreed between sessions"): the curved face, `raise` / `engrave` / `body` /
  /// `surface`, the height in mm and the three ways the sketch is turned on the face. Its sketch is [sketchFeatureId], its shapes [profileRefs].
  final SubShapeRefDto? wrapFaceRef;
  final String? wrapOutput;
  final double? wrapHeight;
  final bool wrapOtherSide;
  final double wrapTurnDegrees;
  final bool wrapMirrored;

  FeatureDto({
    required this.type,
    required this.id,
    required this.locked,
    this.solid,
    this.sketchId,
    this.sketchFeatureId,
    this.extrudeType,
    this.startDistance,
    this.endDistance,
    this.targetBodyIds = const [],
    this.produces = 'none',
    this.planeFeatureId,
    this.planeType,
    this.along,
    this.through,
    this.atFraction,
    this.atDistance,
    this.fromEnd = false,
    this.lineLength,
    this.fractionInUse,
    this.distanceInUse,
    this.curveFeatureId,
    this.curveParameter,
    this.faceRefs = const [],
    this.offset,
    this.lineRef,
    this.pointRef,
    this.edgeRef,
    this.vertexRef,
    this.pointRefs = const [],
    this.origin,
    this.sketchOrigin,
    this.resolvedSketchOrigin,
    this.sketchXAxisRef,
    this.resolvedSketchFrameOrigin,
    this.resolvedSketchXAxis,
    this.resolvedSketchYAxis,
    this.resolvedSketchNormal,
    this.alignedSketchXAxis,
    this.alignedSketchYAxis,
    this.normal,
    this.extent,
    this.xAxis,
    this.yAxis,
    this.edgeRefs = const [],
    this.radius,
    this.distance,
    this.edgeOptions = const {},
    this.axisRef,
    this.angle,
    this.mode,
    this.profileRefs = const [],
    this.pathRefs = const [],
    this.sections = const [],
    this.ruled = false,
    this.thickness,
    this.thicknessDirection = 'outward',
    this.endType = 'distance',
    this.endSide = 'positive',
    this.endRef,
    this.draftAngle,
    this.draftOutward = true,
    this.thinFromClosedProfile,
    this.guideCurves = const [],
    this.hasLostReference = false,
    this.lostReferencePointIds = const [],
    this.movedReferencePointIds = const [],
    this.followedReferencePointIds = const [],
    this.referenceReasons = const {},
    this.lostReferences = const [],
    this.movedReferences = const [],
    this.followedReferences = const [],
    this.sourceBodyIds = const [],
    this.sourceFeatureIds = const [],
    this.mirrorPlane,
    this.direction1,
    this.count1,
    this.spacing1,
    this.reverse1 = false,
    this.direction2,
    this.count2 = 1,
    this.spacing2 = 0.0,
    this.reverse2 = false,
    this.patternType,
    this.axis,
    this.countAngular = 1,
    this.angleTotal = 360.0,
    this.reverseAngular = false,
    this.orientationMode = 'rotate_with_pattern',
    this.skipIndices = const [],
    this.merge = 'keep_separate',
    this.toolFeatureId,
    this.toolFeatureIds = const [],
    this.warnings = const [],
    this.directionRef,
    this.bodyIds = const [],
    this.operation,
    this.curveType,
    this.helixEndRadius,
    this.helixSegments = const [],
    this.helixRightHanded = true,
    this.helixAxisRef,
    this.curveSketchFeatureIdA,
    this.curveSketchFeatureIdB,
    this.helixPitchPoints = const [],
    this.spring,
    this.sketch3D,
    this.fabrication,
    this.fabricationSummary,
    this.toolBodyIds = const [],
    this.consumeToolBodies = true,
    this.targetBodyId,
    this.toolPlaneRef,
    this.toolSurfaceFeatureId,
    this.toolSketchLineRef,
    this.bodyId,
    this.factor,
    this.delta,
    this.moveBodyCopy,
    this.rotationAxis,
    this.rotationAngleDegrees,
    this.directEditFaceRefs = const [],
    this.facesToRemove = const [],
    this.offsetDistance,
    this.directionDistance,
    this.surfaceFeatureId,
    this.surfaceFeatureIds = const [],
    this.offsetSource,
    this.wrapFaceRef,
    this.wrapOutput,
    this.wrapHeight,
    this.wrapOtherSide = false,
    this.wrapTurnDegrees = 0,
    this.wrapMirrored = false,
  });

  factory FeatureDto.fromJson(Map<String, dynamic> json) => FeatureDto(
        type: json['type'] as String,
        id: json['id'] as String,
        locked: json['locked'] as bool,
        solid: json['solid'] as bool?,
        sketchId: json['sketch_id'] as String?,
        sketchFeatureId: json['sketch_feature_id'] as String?,
        extrudeType: json['extrude_type'] as String?,
        startDistance: (json['start_distance'] as num?)?.toDouble(),
        endDistance: (json['end_distance'] as num?)?.toDouble(),
        targetBodyIds: (json['target_body_ids'] as List?)?.cast<String>() ?? const [],
        produces: json['produces'] as String? ?? 'none',
        planeFeatureId: json['plane_feature_id'] as String?,
        planeType: json['plane_type'] as String?,
        along: json['along'] is Map<String, dynamic> ? PathRefDto.fromJson(json['along'] as Map<String, dynamic>) : null,
        through: json['through'] is Map<String, dynamic> ? PointRefDto.fromJson(json['through'] as Map<String, dynamic>) : null,
        atFraction: (json['at_fraction'] as num?)?.toDouble(),
        atDistance: (json['at_distance'] as num?)?.toDouble(),
        fromEnd: json['from_end'] as bool? ?? false,
        lineLength: (json['line_length'] as num?)?.toDouble(),
        fractionInUse: (json['fraction_in_use'] as num?)?.toDouble(),
        distanceInUse: (json['distance_in_use'] as num?)?.toDouble(),
        curveFeatureId: json['curve_feature_id'] as String?,
        curveParameter: (json['curve_parameter'] as num?)?.toDouble(),
        faceRefs: (json['face_refs'] as List?)
                ?.map((r) => PlaneRefDto.fromJson(r as Map<String, dynamic>))
                .toList() ??
            const [],
        offset: (json['offset'] as num?)?.toDouble(),
        lineRef: json['line_ref'] == null
            ? null
            : SketchEntityRefDto.fromJson(json['line_ref'] as Map<String, dynamic>),
        pointRef: json['point_ref'] == null
            ? null
            : SketchEntityRefDto.fromJson(json['point_ref'] as Map<String, dynamic>),
        edgeRef: json['edge_ref'] == null
            ? null
            : SubShapeRefDto.fromJson(json['edge_ref'] as Map<String, dynamic>),
        vertexRef: json['vertex_ref'] == null
            ? null
            : SubShapeRefDto.fromJson(json['vertex_ref'] as Map<String, dynamic>),
        pointRefs: (json['point_refs'] as List?)
                ?.map((r) => PointRefDto.fromJson(r as Map<String, dynamic>))
                .toList() ??
            const [],
        origin: json['origin'] is List ? (json['origin'] as List).map((v) => (v as num).toDouble()).toList() : null,
        sketchOrigin: json['origin'] is Map ? SketchOriginDto.fromJson(json['origin'] as Map<String, dynamic>) : null,
        resolvedSketchOrigin: (json['resolved_origin'] as List?)?.map((v) => (v as num).toDouble()).toList(),
        sketchXAxisRef: json['x_axis_ref'] is Map<String, dynamic> ? PathRefDto.fromJson(json['x_axis_ref'] as Map<String, dynamic>) : null,
        resolvedSketchFrameOrigin: _doubleList(json['resolved_frame_origin']),
        resolvedSketchXAxis: _doubleList(json['resolved_x_axis']),
        resolvedSketchYAxis: _doubleList(json['resolved_y_axis']),
        resolvedSketchNormal: _doubleList(json['resolved_normal']),
        alignedSketchXAxis: _doubleList(json['aligned_x_axis']),
        alignedSketchYAxis: _doubleList(json['aligned_y_axis']),
        normal: (json['normal'] as List?)?.map((v) => (v as num).toDouble()).toList(),
        extent: json['type'] == 'create_plane' ? (json['extent'] as List?)?.map((v) => (v as num).toDouble()).toList() : null,
        xAxis: (json['x_axis'] as List?)?.map((v) => (v as num).toDouble()).toList(),
        yAxis: (json['y_axis'] as List?)?.map((v) => (v as num).toDouble()).toList(),
        edgeRefs: (json['edge_refs'] as List?)
                ?.map((r) => SubShapeRefDto.fromJson(r as Map<String, dynamic>))
                .toList() ??
            const [],
        radius: (json['radius'] as num?)?.toDouble(),
        distance: (json['distance'] as num?)?.toDouble(),
        edgeOptions: (json['edge_options'] as Map<String, dynamic>?)?.map(
              (k, v) => MapEntry(int.parse(k), ChamferEdgeOptionsDto.fromJson(v as Map<String, dynamic>)),
            ) ??
            const {},
        // A Revolve's axis is `axis` (an axis reference); its Sketch Line, when it is one. (A Helix curve feature's `axis_ref` is a
        // plane ref and is `helixAxisRef`'s, not read here.)
        axisRef: json['axis'] is Map<String, dynamic> && (json['axis'] as Map<String, dynamic>)['sketch_line_ref'] is Map<String, dynamic>
            ? SketchEntityRefDto.fromJson((json['axis'] as Map<String, dynamic>)['sketch_line_ref'] as Map<String, dynamic>)
            : null,
        angle: (json['angle'] as num?)?.toDouble(),
        mode: json['mode'] as String?,
        profileRefs: (json['profile_refs'] as List?)
                ?.map((r) => SketchEntityRefDto.fromJson(r as Map<String, dynamic>))
                .toList() ??
            const [],
        pathRefs: (json['path_refs'] as List?)
                ?.map((r) => PathRefDto.fromJson(r as Map<String, dynamic>))
                .toList() ??
            const [],
        sections: (json['sections'] as List?)
                ?.map((s) => LoftSectionDto.fromJson(s as Map<String, dynamic>))
                .toList() ??
            const [],
        ruled: json['ruled'] as bool? ?? false,
        thickness: (json['thickness'] as num?)?.toDouble(),
        thicknessDirection: json['thickness_direction'] as String? ?? 'outward',
        endType: json['end_type'] as String? ?? 'distance',
        endSide: json['end_side'] as String? ?? 'positive',
        endRef: json['end_ref'] == null ? null : PlaneRefDto.fromJson(json['end_ref'] as Map<String, dynamic>),
        draftAngle: (json['draft_angle'] as num?)?.toDouble(),
        draftOutward: json['draft_outward'] as bool? ?? true,
        thinFromClosedProfile: json['thin_from_closed_profile'] as bool?,
        guideCurves: (json['guide_curves'] as List?)
                ?.map((guide) => (guide as List)
                    .map((r) => PathRefDto.fromJson(r as Map<String, dynamic>))
                    .toList())
                .toList() ??
            const [],
        hasLostReference: json['has_lost_reference'] as bool? ?? false,
        lostReferencePointIds: (json['lost_reference_point_ids'] as List?)?.cast<String>() ?? const [],
        movedReferencePointIds: (json['moved_reference_point_ids'] as List?)?.cast<String>() ?? const [],
        followedReferencePointIds: (json['followed_reference_point_ids'] as List?)?.cast<String>() ?? const [],
        referenceReasons: (json['reference_reasons'] as Map?)?.map((k, v) => MapEntry(k as String, v as String)) ?? const {},
        lostReferences: (json['lost_references'] as List?)?.cast<String>() ?? const [],
        movedReferences: (json['moved_references'] as List?)?.cast<String>() ?? const [],
        followedReferences: (json['followed_references'] as List?)?.cast<String>() ?? const [],
        sourceBodyIds: (json['source_body_ids'] as List?)?.cast<String>() ?? const [],
        sourceFeatureIds: (json['source_feature_ids'] as List?)?.cast<String>() ?? const [],
        mirrorPlane: json['mirror_plane'] == null
            ? null
            : PlaneRefDto.fromJson(json['mirror_plane'] as Map<String, dynamic>),
        direction1: json['direction_1'] == null
            ? null
            : AxisRefDto.fromJson(json['direction_1'] as Map<String, dynamic>),
        count1: json['count_1'] as int?,
        spacing1: (json['spacing_1'] as num?)?.toDouble(),
        reverse1: json['reverse_1'] as bool? ?? false,
        direction2: json['direction_2'] == null
            ? null
            : AxisRefDto.fromJson(json['direction_2'] as Map<String, dynamic>),
        count2: json['count_2'] as int? ?? 1,
        spacing2: (json['spacing_2'] as num?)?.toDouble() ?? 0.0,
        reverse2: json['reverse_2'] as bool? ?? false,
        patternType: json['pattern_type'] as String?,
        axis: json['axis'] == null
            ? null
            : AxisRefDto.fromJson(json['axis'] as Map<String, dynamic>),
        countAngular: json['count_angular'] as int? ?? 1,
        angleTotal: (json['angle_total'] as num?)?.toDouble() ?? 360.0,
        reverseAngular: json['reverse_angular'] as bool? ?? false,
        orientationMode: json['orientation_mode'] as String? ?? 'rotate_with_pattern',
        skipIndices: (json['skip_indices'] as List?)?.cast<int>() ?? const [],
        merge: json['merge'] as String? ?? 'keep_separate',
        toolFeatureId: json['tool_feature_id'] as String?,
        toolFeatureIds: (json['tool_feature_ids'] as List?)?.cast<String>() ??
            ((json['tool_feature_id'] as String?) != null ? [json['tool_feature_id'] as String] : const []),
        warnings: json['type'] == 'sketch_3d'
            ? [for (final w in Sketch3DAnswer.fromJson(json).warnings) w.words]
            : json['type'] == 'fabrication'
            ? [for (final w in FabricationAnswer(json).warnings) w.message]
            : (json['warnings'] as List?)?.cast<String>() ?? const [],
        directionRef: json['direction_ref'] == null
            ? null
            : AxisRefDto.fromJson(json['direction_ref'] as Map<String, dynamic>),
        bodyIds: (json['body_ids'] as List?)?.cast<String>() ?? const [],
        operation: json['operation'] as String?,
        curveType: json['curve_type'] as String?,
        helixEndRadius: json['curve_type'] == 'helix' ? (json['end_radius'] as num?)?.toDouble() : null,
        helixSegments: json['curve_type'] == 'helix'
            ? [
                for (final s in (json['segments'] as List? ?? const []).cast<Map<String, dynamic>>())
                  (pitch: (s['pitch'] as num).toDouble(), turns: (s['turns'] as num).toDouble()),
              ]
            : const [],
        helixRightHanded: json['right_handed'] as bool? ?? true,
        helixAxisRef: json['curve_type'] == 'helix' && json['axis_ref'] is Map<String, dynamic>
            ? PlaneRefDto.fromJson(json['axis_ref'] as Map<String, dynamic>)
            : null,
        curveSketchFeatureIdA: json['curve_type'] == 'intersection' ? json['sketch_feature_id_a'] as String? : null,
        curveSketchFeatureIdB: json['curve_type'] == 'intersection' ? json['sketch_feature_id_b'] as String? : null,
        helixPitchPoints: json['curve_type'] == 'helix'
            ? [
                for (final p in (json['pitch_points'] as List? ?? const []).cast<Map<String, dynamic>>())
                  (at: (p['at'] as num).toDouble(), pitch: (p['pitch'] as num).toDouble()),
              ]
            : const [],
        spring: json['type'] == 'spring' ? SpringDto.fromJson(json) : null,
        fabricationSummary: json['type'] == 'fabrication' ? _summariseFabrication(json) : null,
        sketch3D: json['type'] == 'sketch_3d' ? Sketch3DAnswer.fromJson(json) : null,
        fabrication: json['type'] == 'fabrication' ? FabricationAnswer(json) : null,
        toolBodyIds: (json['tool_body_ids'] as List?)?.cast<String>() ?? const [],
        consumeToolBodies: json['consume_tool_bodies'] as bool? ?? true,
        targetBodyId: json['target_body_id'] as String?,
        toolPlaneRef: (json['tool'] as Map<String, dynamic>?)?['plane_ref'] == null
            ? null
            : PlaneRefDto.fromJson(
                (json['tool'] as Map<String, dynamic>)['plane_ref'] as Map<String, dynamic>),
        toolSurfaceFeatureId: (json['tool'] as Map<String, dynamic>?)?['surface_feature_id'] as String?,
        toolSketchLineRef: (json['tool'] as Map<String, dynamic>?)?['sketch_line_ref'] == null
            ? null
            : SketchEntityRefDto.fromJson(
                (json['tool'] as Map<String, dynamic>)['sketch_line_ref'] as Map<String, dynamic>),
        bodyId: json['body_id'] as String?,
        factor: (json['factor'] as num?)?.toDouble(),
        delta: (json['delta'] as List?)?.map((v) => (v as num).toDouble()).toList(),
        // Wire key is `make_copy`, not `copy` - see `moveBodyCopy`'s own
        // doc comment for why the backend's own field was renamed away
        // from `copy` (a pydantic.BaseModel.copy() collision).
        moveBodyCopy: json['make_copy'] as bool?,
        rotationAxis: json['rotation_axis'] == null
            ? null
            : AxisRefDto.fromJson(json['rotation_axis'] as Map<String, dynamic>),
        rotationAngleDegrees: (json['rotation_angle_degrees'] as num?)?.toDouble(),
        // `type`-guarded, unlike every other field here: `create_plane`'s
        // own `faceRefs` (above, List<PlaneRefDto>) uses the identical wire
        // key `face_refs` for an unrelated, incompatibly-shaped list - a
        // move_face/delete_face response never has that key confused with
        // this one in practice (the two Feature types are never the same
        // response), but parsing this key unconditionally would crash
        // SubShapeRefDto.fromJson's own required-field casts on a real
        // create_plane response's own PlaneRef-shaped entries.
        directEditFaceRefs: (json['type'] == 'move_face' || json['type'] == 'delete_face')
            ? (json['face_refs'] as List?)
                    ?.map((r) => SubShapeRefDto.fromJson(r as Map<String, dynamic>))
                    .toList() ??
                const []
            : const [],
        facesToRemove: (json['faces_to_remove'] as List?)
                ?.map((r) => SubShapeRefDto.fromJson(r as Map<String, dynamic>))
                .toList() ??
            const [],
        offsetDistance: (json['offset_distance'] as num?)?.toDouble(),
        directionDistance: (json['direction_distance'] as num?)?.toDouble(),
        surfaceFeatureId: json['surface_feature_id'] as String?,
        surfaceFeatureIds: (json['surface_feature_ids'] as List?)?.cast<String>() ?? const [],
        offsetSource: json['source'] == null
            ? null
            : OffsetSourceRefDto.fromJson(json['source'] as Map<String, dynamic>),
        // Only a `"wrap"` Feature has these keys.
        wrapFaceRef: json['type'] == 'wrap' && json['face_ref'] != null
            ? SubShapeRefDto.fromJson(json['face_ref'] as Map<String, dynamic>)
            : null,
        wrapOutput: json['type'] == 'wrap' ? json['output'] as String? : null,
        wrapHeight: json['type'] == 'wrap' ? (json['height'] as num?)?.toDouble() : null,
        wrapOtherSide: json['type'] == 'wrap' && (json['other_side'] as bool? ?? false),
        wrapTurnDegrees: json['type'] == 'wrap' ? (json['turn_degrees'] as num?)?.toDouble() ?? 0 : 0,
        wrapMirrored: json['type'] == 'wrap' && (json['mirrored'] as bool? ?? false),
      );
}

/// A flat, JSON-shaped mesh: each of [vertices]/[normals] is a list of
/// `[x, y, z]` triples (parallel, same length), each entry in
/// [triangleIndices] is an `[a, b, c]` index triple into both, and [edges]
/// is a flat `[x1,y1,z1, x2,y2,z2, ...]` array of real OCCT edge polyline
/// segments (Stage 11 - see backend/app/document/mesh.py's
/// `_extract_edges`), independent of the triangle data above.
class MeshDto {
  final List<List<double>> vertices;
  final List<List<double>> normals;
  final List<List<int>> triangleIndices;
  final List<double> edges;
  // Stage 23: stable per-triangle/per-edge-segment/per-topology-vertex ids -
  // foundation for the 3D viewport's selection mode hit-testing. Default to
  // const [] for backward compatibility with fixtures/fakes that predate
  // this stage and omit these keys entirely (same pattern as `edges` above).
  final List<int> faceIds;
  // Each is the `SubShapeRef.index` of its edge, so a picked edge can be sent as it is and a saved one found again: [MeshDto.fromJson] sees to it.
  // They can have gaps, so none is a place in a list.
  final List<int> edgeIds;
  final List<List<double>> topologyVertices;
  final List<int> topologyVertexIds;
  // On-device feedback: faceEdgeIds[faceId] is the sorted list of edgeIds
  // bounding that face - lets the Fillet flow offer "tap a face to select
  // its whole edge loop" (see PartScreen._toggleFilletFaceEdges). Defaults
  // to const [] for the same backward-compatibility reason as the ids
  // above.
  final List<List<int>> faceEdgeIds;
  // Bug fix (on-device feedback: "create plane"/"new sketch on face" are
  // offered for a curved face, which can't actually be used with either"):
  // faceIsPlanar[faceId] is whether that face is planar - same dense
  // one-entry-per-face shape as faceEdgeIds above, letting the 3D
  // viewport's face-selection context menu gate those two actions (and
  // nothing else - Chamfer/Fillet work on curved faces just fine) on this
  // instead of only finding out via a rejected request after the fact.
  // Defaults to const [] for the same backward-compatibility reason as
  // every other id list here.
  final List<bool> faceIsPlanar;

  /// "line", "circle" (an arc too), "ellipse" or "other" for each of [edgeIds]. Empty when the server does not say, and then the numbers of the
  /// edges are not certain either: see [MeshDto.fromJson].
  final Map<int, String> edgeKinds;

  MeshDto({
    required this.vertices,
    required this.normals,
    required this.triangleIndices,
    this.edges = const [],
    this.faceIds = const [],
    this.edgeIds = const [],
    this.topologyVertices = const [],
    this.topologyVertexIds = const [],
    this.faceEdgeIds = const [],
    this.faceIsPlanar = const [],
    this.edgeKinds = const {},
  });

  /// The server's `edge_ids` leave out edges without length (where three rounded edges meet, the tip of a cone), but a `SubShapeRef` counts them.
  /// `edge_ref_indices` has the right number for each id, and here, and nowhere else, the one becomes the other. An older server does not send it,
  /// and a body that is only a mesh has none: then the ids stay as they are, which is wrong after such an edge.
  factory MeshDto.fromJson(Map<String, dynamic> json) {
    final edgeIds = (json['edge_ids'] as List?)?.cast<int>() ?? const <int>[];
    final faceEdgeIds = [for (final ids in json['face_edge_ids'] as List? ?? const []) (ids as List).cast<int>()];
    final numbers = (json['edge_ref_indices'] as List?)?.cast<int>() ?? const <int>[];
    final kinds = (json['edge_kinds'] as List?)?.cast<String>() ?? const <String>[];
    // All of them or none: a mix would give two edges one number.
    final known = numbers.isNotEmpty && [edgeIds, ...faceEdgeIds].every((ids) => ids.every((id) => id < numbers.length));
    List<int> numbered(List<int> ids) => [for (final id in ids) known ? numbers[id] : id];
    return MeshDto(
      vertices: _triples(json['vertices'] as List),
      normals: _triples(json['normals'] as List),
      triangleIndices: (json['triangle_indices'] as List)
          .map((t) => (t as List).map((v) => v as int).toList())
          .toList(),
      // Defaults to empty rather than required: older fixtures/fakes in
      // tests predate Stage 11 and omit this key entirely.
      edges: (json['edges'] as List?)?.map((v) => (v as num).toDouble()).toList() ?? const [],
      faceIds: (json['face_ids'] as List?)?.map((v) => v as int).toList() ?? const [],
      edgeIds: numbered(edgeIds),
      topologyVertices: json['topology_vertices'] == null
          ? const []
          : _triples(json['topology_vertices'] as List),
      topologyVertexIds:
          (json['topology_vertex_ids'] as List?)?.map((v) => v as int).toList() ?? const [],
      faceEdgeIds: [for (final ids in faceEdgeIds) numbered(ids)],
      faceIsPlanar: (json['face_is_planar'] as List?)?.map((v) => v as bool).toList() ?? const [],
      edgeKinds: {
        if (known && kinds.length == numbers.length)
          for (final (id, kind) in kinds.indexed) numbers[id]: kind,
      },
    );
  }

  static List<List<double>> _triples(List raw) =>
      raw.map((t) => (t as List).map((v) => (v as num).toDouble()).toList()).toList();
}

/// Prompt A3: one entry of `GET /mesh`'s response, which the backend
/// (Prompt A1) changed from a single combined `{source, mesh}` object to a
/// JSON array of these - one per independently-tessellated Body, or a
/// single `source: "placeholder"` entry while the Part has no
/// ExtrudeFeature yet. [bodyId] is the stable, deterministic Body id (see
/// the backend's `ExtrudeFeature` docstring) - stable across recomputes as
/// long as the Body isn't merged into another. [mesh]'s `faceIds`/
/// `edgeIds`/`topologyVertexIds` are only unique *within* this one Body's
/// own tessellation, not globally across the array - see
/// `SelectionEntityRef.bodyId` for how the client keeps hit-test entities
/// globally unique despite that.
///
/// On-device follow-up (post hide/rollback bug fix): [hidden] is the
/// client's own plain Hide/Show state, echoed back rather than used to
/// drop the entry - every Body always has an entry here now, hidden or
/// not, so the Build Tree's Bodies section can keep listing (and offering
/// Show again for) a hidden one. `PartScreen` is responsible for excluding
/// a [hidden] entry from the 3D viewport/camera-fit itself; this DTO just
/// carries the flag through. Always `false` for the `source: "placeholder"`
/// case - there is nothing to hide yet at that point.
/// [DocumentApiClient.getPartDrawing]'s result.
class PartDrawingDto {
  final Uint8List png;

  /// Overall size in mm along world X, Y and Z, or null if the server did
  /// not report it.
  final List<double>? boundingBoxSize;

  const PartDrawingDto({required this.png, this.boundingBoxSize});
}

class BodyMeshDto {
  final String bodyId;
  final String source;
  final MeshDto mesh;
  final bool hidden;

  /// True for a `SurfaceFeature`'s own non-solid shell, false for a real
  /// solid Body - both come back tagged `source: "computed"`, so this is
  /// what lets [PartScreen] keep a Surface out of the Build Tree's Bodies
  /// section (and the viewport's own body-selection lists), listing it
  /// under Surfaces instead. See `app.document.schemas.BodyMeshResponse`'s
  /// own docstring.
  final bool isSurface;

  /// True for a `CurveFeature`'s own wire-only body (a Helix/Intersection
  /// curve, registered under `body_id == <that CurveFeature's own Feature
  /// id>`) - `mesh.edges` is populated, `mesh.vertices`/`triangleIndices`
  /// are empty (no faces). Mirrors [isSurface]'s own role exactly: both
  /// come back tagged `source: "computed"`, so this is what lets
  /// [PartScreen] keep a Curve out of the Build Tree's Bodies/Surfaces
  /// sections, listing it under its own Curves section instead. See
  /// `app.document.schemas.BodyMeshResponse`'s own docstring.
  final bool isCurve;

  /// Differs whenever anything in [mesh] does, and says nothing about the rest. Null from an older server.
  final String? meshKey;

  /// What the server calls it: a member of a fabrication by its section. Null for a body that has no name of its own.
  final String? name;

  BodyMeshDto({
    required this.bodyId,
    required this.source,
    required this.mesh,
    this.hidden = false,
    this.isSurface = false,
    this.isCurve = false,
    this.meshKey,
    this.name,
  });

  /// [held]: meshes already here, by [meshKey]. Such a body gets that same object, whether or not the server sent its mesh again.
  factory BodyMeshDto.fromJson(Map<String, dynamic> json, {Map<String, MeshDto> held = const {}}) => BodyMeshDto(
        bodyId: json['body_id'] as String,
        source: json['source'] as String,
        meshKey: json['mesh_key'] as String?,
        name: json['name'] as String?,
        mesh: held[json['mesh_key']] ?? MeshDto.fromJson(json['mesh'] as Map<String, dynamic>),
        hidden: json['hidden'] as bool? ?? false,
        isSurface: json['is_surface'] as bool? ?? false,
        isCurve: json['is_curve'] as bool? ?? false,
      );
}

/// The wire form of `app.document.models.RigidTransform` - translation +
/// axis-angle rotation, applied rotate-then-translate (see that backend
/// dataclass's own docstring for why axis-angle, not a quaternion, is this
/// codebase's convention).
class RigidTransformDto {
  final List<double> translation;
  final List<double> rotationAxis;
  final double rotationAngleDegrees;

  RigidTransformDto({
    required this.translation,
    required this.rotationAxis,
    required this.rotationAngleDegrees,
  });

  factory RigidTransformDto.fromJson(Map<String, dynamic> json) => RigidTransformDto(
        translation: (json['translation'] as List).map((v) => (v as num).toDouble()).toList(),
        rotationAxis: (json['rotation_axis'] as List).map((v) => (v as num).toDouble()).toList(),
        rotationAngleDegrees: (json['rotation_angle_degrees'] as num).toDouble(),
      );

  /// Assembly support Phase 5: the Move/Rotate gizmo's own persistence call
  /// (`DocumentApiClient.updateOccurrenceTransform`) is the first thing that
  /// ever needs to *send* a `RigidTransformDto`, not just parse one back -
  /// the backend's own `RigidTransformResponse` schema is symmetric (see
  /// that schema's own docstring), so this mirrors its wire shape exactly.
  Map<String, dynamic> toJson() => {
        'translation': translation,
        'rotation_axis': rotationAxis,
        'rotation_angle_degrees': rotationAngleDegrees,
      };

  /// Assembly support Phase 5: value equality - the Move/Rotate gizmo's own
  /// wiring (`PartViewport.didUpdateWidget`) needs a real `!=` check on this
  /// type to know when the *value* actually changed, not merely when a new
  /// object instance was built for it (the identity-based default every
  /// plain Dart class gets otherwise) - see `PartViewport.bodies`'s own doc
  /// comment for why this codebase's change-detection convention already
  /// depends on this for every other comparable field.
  @override
  bool operator ==(Object other) =>
      other is RigidTransformDto &&
      _doubleListEquals(other.translation, translation) &&
      _doubleListEquals(other.rotationAxis, rotationAxis) &&
      other.rotationAngleDegrees == rotationAngleDegrees;

  @override
  int get hashCode => Object.hash(
        Object.hashAll(translation),
        Object.hashAll(rotationAxis),
        rotationAngleDegrees,
      );

  @override
  String toString() =>
      'RigidTransformDto(translation: $translation, rotationAxis: $rotationAxis, '
      'rotationAngleDegrees: $rotationAngleDegrees)';
}

bool _doubleListEquals(List<double> a, List<double> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// One occurrence's row of `GET /parts/{id}/constraint-status`.
enum ConstraintState { fixed, fullyConstrained, underConstrained, overConstrained }

/// One motion an under-constrained occurrence can still make (`FreeMotion` in `schemas.py`), in the occurrence's own
/// part frame. [kind] is `slide` ([direction]), `spin` ([axis], [through]) or `screw` (also [pitchPerTurn]). A list of
/// them is a basis of the free space: any mix is free too.
class FreeMotionDto {
  final String kind;
  final List<double>? direction;
  final List<double>? axis;
  final List<double>? through;
  final double? pitchPerTurn;

  const FreeMotionDto({required this.kind, this.direction, this.axis, this.through, this.pitchPerTurn});

  static List<double>? _vector(Object? raw) => raw is List ? [for (final c in raw) (c as num).toDouble()] : null;

  factory FreeMotionDto.fromJson(Map<String, dynamic> json) => FreeMotionDto(
        kind: json['kind'] as String,
        direction: _vector(json['direction']),
        axis: _vector(json['axis']),
        through: _vector(json['through']),
        pitchPerTurn: (json['pitch_per_turn'] as num?)?.toDouble(),
      );
}

class ConstraintStatusDto {
  final ConstraintState state;

  /// The occurrence's own mobility (0 for fixed / fully constrained).
  final int dof;

  /// What an under-constrained occurrence can still do; empty for every other state.
  final List<FreeMotionDto> freeMotions;

  /// M1 (`app.document.rigid_sets`): the rigid set the occurrence moves as one with - its id is the occurrence id of the set's first member (its
  /// lead). Null outside a set, for a set locked to a fixed part (its members read fully constrained) and for a backend that predates the field.
  final String? rigidSet;

  const ConstraintStatusDto({required this.state, required this.dof, this.freeMotions = const [], this.rigidSet});

  factory ConstraintStatusDto.fromJson(Map<String, dynamic> json) => ConstraintStatusDto(
        state: switch (json['status'] as String) {
          'fixed' => ConstraintState.fixed,
          'fully_constrained' => ConstraintState.fullyConstrained,
          'over_constrained' => ConstraintState.overConstrained,
          _ => ConstraintState.underConstrained,
        },
        dof: (json['dof'] as num?)?.toInt() ?? 0,
        freeMotions: [
          for (final m in (json['free_motions'] as List? ?? const [])) FreeMotionDto.fromJson(m as Map<String, dynamic>),
        ],
        rigidSet: json['rigid_set'] as String?,
      );
}

/// `constraint` on an [AssemblyTreeNodeDto] (`docs/assembly-tree/spec.md` section 1): what `constraint-status` says about the occurrence within
/// its parent Part, plus how many of the parent's mates touching it are broken / near.
class AssemblyTreeConstraintDto {
  final ConstraintState status;
  final int dof;
  final String? rigidSet;
  final int brokenMates;
  final int nearMates;

  const AssemblyTreeConstraintDto({
    required this.status,
    this.dof = 0,
    this.rigidSet,
    this.brokenMates = 0,
    this.nearMates = 0,
  });

  /// Null for a status this client does not know (or none): the row then has no constraint state rather than a made-up one.
  static AssemblyTreeConstraintDto? tryFromJson(Map<String, dynamic> json) {
    final status = switch (json['status']) {
      'fixed' => ConstraintState.fixed,
      'fully_constrained' => ConstraintState.fullyConstrained,
      'over_constrained' => ConstraintState.overConstrained,
      'under_constrained' => ConstraintState.underConstrained,
      _ => null,
    };
    if (status == null) return null;
    return AssemblyTreeConstraintDto(
      status: status,
      dof: (json['dof'] as num?)?.toInt() ?? 0,
      rigidSet: json['rigid_set'] as String?,
      brokenMates: (json['broken_mates'] as num?)?.toInt() ?? 0,
      nearMates: (json['near_mates'] as num?)?.toInt() ?? 0,
    );
  }
}

/// `mates` on an assembly level. [broken] / [near] / [held] / [lost] are null without `status=true` (and when the level's status failed).
class AssemblyTreeMatesDto {
  final int count;
  final int suppressed;
  final int? broken;
  final int? near;
  final int? held;
  final int? lost;

  const AssemblyTreeMatesDto({required this.count, this.suppressed = 0, this.broken, this.near, this.held, this.lost});

  factory AssemblyTreeMatesDto.fromJson(Map<String, dynamic> json) => AssemblyTreeMatesDto(
        count: (json['count'] as num?)?.toInt() ?? 0,
        suppressed: (json['suppressed'] as num?)?.toInt() ?? 0,
        broken: (json['broken'] as num?)?.toInt(),
        near: (json['near'] as num?)?.toInt(),
        held: (json['held'] as num?)?.toInt(),
        lost: (json['lost'] as num?)?.toInt(),
      );
}

/// `patterns` on an assembly level (pattern copies are not nodes).
class AssemblyTreePatternsDto {
  final int count;
  final int suppressed;

  const AssemblyTreePatternsDto({required this.count, this.suppressed = 0});

  factory AssemblyTreePatternsDto.fromJson(Map<String, dynamic> json) => AssemblyTreePatternsDto(
        count: (json['count'] as num?)?.toInt() ?? 0,
        suppressed: (json['suppressed'] as num?)?.toInt() ?? 0,
      );
}

/// `problems`, rolled up over an assembly's subtree (spec section 6). [broken] / [overConstrained] / [near] are null without `status=true`.
class AssemblyTreeProblemsDto {
  final int missing;
  final int cycles;
  final int? broken;
  final int? overConstrained;
  final int? near;

  const AssemblyTreeProblemsDto({this.missing = 0, this.cycles = 0, this.broken, this.overConstrained, this.near});

  factory AssemblyTreeProblemsDto.fromJson(Map<String, dynamic> json) => AssemblyTreeProblemsDto(
        missing: (json['missing'] as num?)?.toInt() ?? 0,
        cycles: (json['cycles'] as num?)?.toInt() ?? 0,
        broken: (json['broken'] as num?)?.toInt(),
        overConstrained: (json['over_constrained'] as num?)?.toInt(),
        near: (json['near'] as num?)?.toInt(),
      );
}

/// One user folder of an assembly level (`docs/assembly-tree/spec.md` section 15): [occurrenceIds] are ids of that level's own occurrences,
/// in the Part's occurrence order. Display only.
class AssemblyTreeFolderDto {
  final String id;
  final String name;
  final List<String> occurrenceIds;

  const AssemblyTreeFolderDto({required this.id, required this.name, this.occurrenceIds = const []});

  factory AssemblyTreeFolderDto.fromJson(Map<String, dynamic> json) => AssemblyTreeFolderDto(
        id: json['id'] as String,
        name: json['name'] as String? ?? '',
        occurrenceIds: [for (final o in json['occurrence_ids'] as List? ?? const []) o as String],
      );

  static List<AssemblyTreeFolderDto> listFromJson(Object? json) =>
      [for (final f in json as List? ?? const []) AssemblyTreeFolderDto.fromJson(f as Map<String, dynamic>)];
}

/// One placed occurrence in `GET /parts/{part_id}/assembly-tree` (`docs/assembly-tree/spec.md` section 1). [path] is unique in the response.
class AssemblyTreeNodeDto {
  final String occurrenceId;
  final List<String> path;
  final String? externalRef;
  final String? refPartId;
  final String? resolvedPartId;
  final String? partName;
  final String? nameOverride;

  /// `assembly`, `part` or `missing`.
  final String kind;
  final bool fixed;
  final bool hidden;
  final bool suppressed;
  final String? color;

  /// Null without `status`, and for an occurrence `constraint-status` leaves out.
  final AssemblyTreeConstraintDto? constraint;
  final int? featureCount;
  final int? placements;

  /// The Part is already open above this node (placed inside itself).
  final bool cycle;

  /// A cap stopped the walk below this node.
  final bool truncated;

  /// With `status`: this assembly level's status could not be computed. Not the same as status not being asked for.
  final bool statusFailed;
  final AssemblyTreeMatesDto? mates;
  final AssemblyTreePatternsDto? patterns;
  final AssemblyTreeProblemsDto? problems;

  /// The placed Part's user folders (spec section 15) on a walked assembly node; empty elsewhere (and from a backend before version 5).
  final List<AssemblyTreeFolderDto> folders;
  final List<AssemblyTreeNodeDto> children;

  const AssemblyTreeNodeDto({
    required this.occurrenceId,
    required this.path,
    this.externalRef,
    this.refPartId,
    this.resolvedPartId,
    this.partName,
    this.nameOverride,
    this.kind = 'part',
    this.fixed = false,
    this.hidden = false,
    this.suppressed = false,
    this.color,
    this.constraint,
    this.featureCount,
    this.placements,
    this.cycle = false,
    this.truncated = false,
    this.statusFailed = false,
    this.mates,
    this.patterns,
    this.problems,
    this.folders = const [],
    this.children = const [],
  });

  factory AssemblyTreeNodeDto.fromJson(Map<String, dynamic> json) {
    final constraint = json['constraint'] as Map<String, dynamic>?;
    final mates = json['mates'] as Map<String, dynamic>?;
    final patterns = json['patterns'] as Map<String, dynamic>?;
    final problems = json['problems'] as Map<String, dynamic>?;
    final children = json['children'] as List? ?? const [];
    return AssemblyTreeNodeDto(
      occurrenceId: json['occurrence_id'] as String,
      path: [for (final p in json['path'] as List) p as String],
      externalRef: json['external_ref'] as String?,
      refPartId: json['ref_part_id'] as String?,
      resolvedPartId: json['resolved_part_id'] as String?,
      partName: json['part_name'] as String?,
      nameOverride: json['name_override'] as String?,
      kind: json['kind'] as String? ?? 'part',
      fixed: json['fixed'] as bool? ?? false,
      hidden: json['hidden'] as bool? ?? false,
      suppressed: json['suppressed'] as bool? ?? false,
      color: json['color'] as String?,
      constraint: constraint == null ? null : AssemblyTreeConstraintDto.tryFromJson(constraint),
      featureCount: (json['feature_count'] as num?)?.toInt(),
      placements: (json['placements'] as num?)?.toInt(),
      cycle: json['cycle'] as bool? ?? false,
      truncated: json['truncated'] as bool? ?? false,
      statusFailed: json['status_failed'] as bool? ?? false,
      mates: mates == null ? null : AssemblyTreeMatesDto.fromJson(mates),
      patterns: patterns == null ? null : AssemblyTreePatternsDto.fromJson(patterns),
      problems: problems == null ? null : AssemblyTreeProblemsDto.fromJson(problems),
      folders: AssemblyTreeFolderDto.listFromJson(json['folders']),
      children: children.isEmpty
          ? const []
          : [for (final c in children) AssemblyTreeNodeDto.fromJson(c as Map<String, dynamic>)],
    );
  }
}

/// `GET /parts/{part_id}/assembly-tree`: the whole hierarchy below one Part (`docs/assembly-tree/spec.md` section 1).
///
/// [statusIncluded] is whether the call asked for `status=true`; without it every status field is null. [statusIncomplete] (only with status)
/// means some level has [statusFailed], which is different from status not being asked for. [truncatedDepth] / [truncatedNodes] mean the tree
/// is incomplete and the problem counts cover only what is listed.
class AssemblyTreeResponseDto {
  final String partId;
  final String partName;

  /// `assembly` or `part`.
  final String kind;
  final int featureCount;
  final bool statusIncluded;
  final AssemblyTreeMatesDto? mates;
  final AssemblyTreePatternsDto? patterns;
  final AssemblyTreeProblemsDto? problems;

  /// The root's own level's user folders (spec section 15); empty when [kind] is `part`.
  final List<AssemblyTreeFolderDto> folders;
  final List<AssemblyTreeNodeDto> children;
  final bool truncated;
  final int nodeCount;
  final int maxDepth;
  final int maxNodes;
  final bool truncatedDepth;
  final bool truncatedNodes;
  final bool statusFailed;
  final bool statusIncomplete;

  const AssemblyTreeResponseDto({
    required this.partId,
    required this.partName,
    this.kind = 'part',
    this.featureCount = 0,
    this.statusIncluded = false,
    this.mates,
    this.patterns,
    this.problems,
    this.folders = const [],
    this.children = const [],
    this.truncated = false,
    this.nodeCount = 0,
    this.maxDepth = 32,
    this.maxNodes = 10000,
    this.truncatedDepth = false,
    this.truncatedNodes = false,
    this.statusFailed = false,
    this.statusIncomplete = false,
  });

  factory AssemblyTreeResponseDto.fromJson(Map<String, dynamic> json) {
    final mates = json['mates'] as Map<String, dynamic>?;
    final patterns = json['patterns'] as Map<String, dynamic>?;
    final problems = json['problems'] as Map<String, dynamic>?;
    return AssemblyTreeResponseDto(
      partId: json['part_id'] as String,
      partName: json['part_name'] as String? ?? '',
      kind: json['kind'] as String? ?? 'part',
      featureCount: (json['feature_count'] as num?)?.toInt() ?? 0,
      statusIncluded: json['status_included'] as bool? ?? false,
      mates: mates == null ? null : AssemblyTreeMatesDto.fromJson(mates),
      patterns: patterns == null ? null : AssemblyTreePatternsDto.fromJson(patterns),
      problems: problems == null ? null : AssemblyTreeProblemsDto.fromJson(problems),
      folders: AssemblyTreeFolderDto.listFromJson(json['folders']),
      children: [for (final c in json['children'] as List? ?? const []) AssemblyTreeNodeDto.fromJson(c as Map<String, dynamic>)],
      truncated: json['truncated'] as bool? ?? false,
      nodeCount: (json['node_count'] as num?)?.toInt() ?? 0,
      maxDepth: (json['max_depth'] as num?)?.toInt() ?? 32,
      maxNodes: (json['max_nodes'] as num?)?.toInt() ?? 10000,
      truncatedDepth: json['truncated_depth'] as bool? ?? false,
      truncatedNodes: json['truncated_nodes'] as bool? ?? false,
      statusFailed: json['status_failed'] as bool? ?? false,
      statusIncomplete: json['status_incomplete'] as bool? ?? false,
    );
  }
}

/// One unique Part's own local-space geometry within a [GetAssemblyMesh]
/// response - see `app.document.schemas.AssemblyBodyGeometry`'s own
/// docstring. Computed once per Part id regardless of how many
/// [AssemblyOccurrenceInstanceDto]s place it - the instancing
/// `DocumentApiClient.getAssemblyMesh` exists to provide.
class AssemblyBodyGeometryDto {
  final String partId;
  final List<BodyMeshDto> bodies;

  AssemblyBodyGeometryDto({required this.partId, required this.bodies});

  factory AssemblyBodyGeometryDto.fromJson(Map<String, dynamic> json) => AssemblyBodyGeometryDto(
        partId: json['part_id'] as String,
        bodies: (json['bodies'] as List)
            .map((b) => BodyMeshDto.fromJson(b as Map<String, dynamic>))
            .toList(),
      );
}

/// One placed instance within a [GetAssemblyMesh] response - either the
/// requested root Part's own local content ([occurrencePath] empty, the
/// identity transform) or one Occurrence somewhere in the resolved tree.
/// See `app.document.schemas.AssemblyOccurrenceInstance`'s own docstring
/// for why [occurrencePath] (not just the Occurrence's own id) is the
/// stable per-instance key - the same Part definition can be placed more
/// than once, at different paths, with different transforms.
class AssemblyOccurrenceInstanceDto {
  final List<String> occurrencePath;
  final String partId;
  final RigidTransformDto worldTransform;
  final bool hidden;

  /// Bug report (assembly testing): mirrors `Occurrence.color` - echoed
  /// straight from the placing Occurrence, `null` meaning "no override,
  /// render with the viewport's own default body colour". See
  /// [OccurrenceDto.color]'s own doc comment.
  final String? color;

  /// The Appearance tool (`docs/appearance-tool-scope.md` V3): this instance's resolved appearance as seen from the
  /// requested root (only the fields something sets; empty = nothing), and the faces that look different from it,
  /// keyed `'$bodyId|$faceIndex'` (empty when every face looks alike). The backend resolves them with the same rule the
  /// glb's materials and `appearance_rule.dart` use.
  final Map<String, dynamic> appearance;
  final Map<String, Map<String, dynamic>> faceAppearances;

  AssemblyOccurrenceInstanceDto({
    required this.occurrencePath,
    required this.partId,
    required this.worldTransform,
    this.hidden = false,
    this.color,
    this.appearance = const {},
    this.faceAppearances = const {},
  });

  factory AssemblyOccurrenceInstanceDto.fromJson(Map<String, dynamic> json) =>
      AssemblyOccurrenceInstanceDto(
        occurrencePath: (json['occurrence_path'] as List).cast<String>(),
        partId: json['part_id'] as String,
        worldTransform: RigidTransformDto.fromJson(json['world_transform'] as Map<String, dynamic>),
        hidden: json['hidden'] as bool? ?? false,
        color: json['color'] as String?,
        appearance: (json['appearance'] as Map?)?.cast<String, dynamic>() ?? const {},
        faceAppearances: {
          for (final f in (json['face_appearances'] as List?) ?? const [])
            '${(f as Map)['body_id']}|${(f['face_index'] as num).toInt()}': (f['appearance'] as Map).cast<String, dynamic>(),
        },
      );

  /// This instance with [worldTransform] and [hidden] replaced (everything else kept: a gizmo drag, a shown scene).
  AssemblyOccurrenceInstanceDto copyWith({RigidTransformDto? worldTransform, bool? hidden}) => AssemblyOccurrenceInstanceDto(
        occurrencePath: occurrencePath,
        partId: partId,
        worldTransform: worldTransform ?? this.worldTransform,
        hidden: hidden ?? this.hidden,
        color: color,
        appearance: appearance,
        faceAppearances: faceAppearances,
      );
}

/// The live, editable counterpart to [AssemblyOccurrenceInstanceDto] -
/// `app.document.models.Occurrence` itself, what the Assembly tree's own
/// "components" list reads from ([DocumentApiClient.listOccurrences]),
/// unlike that geometry-fetch-only, world-transform-already-composed DTO.
class OccurrenceDto {
  final String id;
  final String? externalRef;

  /// Mirrors `Occurrence.part_id` - `null` until the client's compose step
  /// (`AssemblyGraphComposer`) has resolved [externalRef] into a real Part
  /// for this session. Named `resolvedPartId`, not `partId`, so it can't be
  /// mistaken for a stable, always-present identity the way [id] is.
  final String? resolvedPartId;

  final String? nameOverride;
  final RigidTransformDto transform;
  final bool suppressed;
  final bool hidden;

  /// Assembly testing bug fix: mirrors `Occurrence.fixed` - a "Fix"
  /// constraint locking this Occurrence's own transform against the gizmo
  /// and any Mate solve targeting it. See `DocumentApiClient.
  /// updateOccurrence`'s own doc comment for the mutation call, and
  /// `component_context_menu.dart`'s Fix/Float entry for where the user
  /// reaches this.
  final bool fixed;

  /// Bug report (assembly testing): mirrors `Occurrence.color` - a
  /// `"#RRGGBB"` hex override for this Occurrence's own rendered colour, or
  /// `null` for "no override" (render with the viewport's own default body
  /// colour). See `DocumentApiClient.updateOccurrenceColor`'s own doc
  /// comment for the mutation call, and `AssemblyTreePanel`'s colour-disc
  /// row for where the user reaches this.
  final String? color;

  OccurrenceDto({
    required this.id,
    this.externalRef,
    this.resolvedPartId,
    this.nameOverride,
    required this.transform,
    this.suppressed = false,
    this.hidden = false,
    this.fixed = false,
    this.color,
  });

  factory OccurrenceDto.fromJson(Map<String, dynamic> json) => OccurrenceDto(
        id: json['id'] as String,
        externalRef: json['external_ref'] as String?,
        resolvedPartId: json['resolved_part_id'] as String?,
        nameOverride: json['name_override'] as String?,
        transform: RigidTransformDto.fromJson(json['transform'] as Map<String, dynamic>),
        suppressed: json['suppressed'] as bool? ?? false,
        hidden: json['hidden'] as bool? ?? false,
        fixed: json['fixed'] as bool? ?? false,
        color: json['color'] as String?,
      );

  /// Assembly-audit gap `[27]` (`docs/assembly-scope.md`): [DocumentApiClient
  /// .createOccurrence]'s own request body - a full round-trip restore.
  ///
  /// Bug fix (assembly testing: "delete a part, then undo the deletion -
  /// the file could not be found"): [resolvedPartId] now *is* sent - it
  /// used to be deliberately withheld (this doc comment previously argued
  /// "never client-settable", on the theory that only a full reimport
  /// should ever resolve it), which meant an Undo-of-delete always restored
  /// the Occurrence unresolved even though this exact value, read straight
  /// off the still-live [OccurrenceDto] right before the delete, was known
  /// to be correct - the referenced file was never moved or missing, only
  /// the client's own restore payload was throwing the cross-reference
  /// away. The backend (`create_occurrence`) re-validates this against its
  /// own `document.parts` before trusting it, so a stale value here still
  /// can't resurrect a reference to a Part that's genuinely gone.
  Map<String, dynamic> toRestoreJson() => {
        'id': id,
        'external_ref': externalRef,
        'resolved_part_id': resolvedPartId,
        'name_override': nameOverride,
        'transform': transform.toJson(),
        'suppressed': suppressed,
        'hidden': hidden,
        'fixed': fixed,
        'color': color,
      };
}

/// One side of a [MateDto] - see the backend `MateEntityRef`'s own
/// docstring. Exactly one of [subshapeRef]/[planeRef]/[pointRef]/[axisRef]/[midplane] is ever
/// set.
class MateEntityRefDto {
  final String occurrenceId;
  final SubShapeRefDto? subshapeRef;
  final PlaneRefDto? planeRef;
  final PointRefDto? pointRef;

  /// An axis (origin scope O3b: a plan mate names an Origin axis of a component; the backend's `MateEntityRef.axis_ref`).
  final AxisRefDto? axisRef;

  /// A Width mate's side (`docs/width-mate-plan.md`): the mid-plane of two parallel faces. Exactly one of the five ref fields is set.
  final MidplaneRefDto? midplane;

  const MateEntityRefDto({required this.occurrenceId, this.subshapeRef, this.planeRef, this.pointRef, this.axisRef, this.midplane});

  factory MateEntityRefDto.fromJson(Map<String, dynamic> json) => MateEntityRefDto(
        occurrenceId: json['occurrence_id'] as String,
        subshapeRef: json['subshape_ref'] == null
            ? null
            : SubShapeRefDto.fromJson(json['subshape_ref'] as Map<String, dynamic>),
        planeRef: json['plane_ref'] == null
            ? null
            : PlaneRefDto.fromJson(json['plane_ref'] as Map<String, dynamic>),
        pointRef: json['point_ref'] == null
            ? null
            : PointRefDto.fromJson(json['point_ref'] as Map<String, dynamic>),
        axisRef: json['axis_ref'] == null ? null : AxisRefDto.fromJson(json['axis_ref'] as Map<String, dynamic>),
        midplane: json['midplane'] == null
            ? null
            : MidplaneRefDto.fromJson(json['midplane'] as Map<String, dynamic>),
      );

  /// Phase 6 (`docs/assembly-scope.md` §3): the reverse direction -
  /// [DocumentApiClient.createMate]'s own request body needs to send this
  /// shape back out, the same "one schema, both directions" precedent
  /// `SubShapeRefDto` itself already sets client-side (identical to the
  /// backend's own `MateEntityRefResponse` reused verbatim for `MateCreate`).
  Map<String, dynamic> toJson() => {
        'occurrence_id': occurrenceId,
        if (subshapeRef != null) 'subshape_ref': subshapeRef!.toJson(),
        if (planeRef != null) 'plane_ref': planeRef!.toJson(),
        if (pointRef != null) 'point_ref': pointRef!.toJson(),
        if (axisRef != null) 'axis_ref': axisRef!.toJson(),
        if (midplane != null) 'midplane': midplane!.toJson(),
      };
}

/// The wire counterpart to the backend's `MidplaneRefSchema`: two parallel plane-like refs. [a] lives in the owning
/// reference's occurrence, [b] in [bOccurrenceId] (null = the same occurrence; otherwise another occurrence under the same
/// top-level one, e.g. two bars of a frame).
class MidplaneRefDto {
  final PlaneRefDto a;
  final PlaneRefDto b;
  final String? bOccurrenceId;

  const MidplaneRefDto({required this.a, required this.b, this.bOccurrenceId});

  factory MidplaneRefDto.fromJson(Map<String, dynamic> json) => MidplaneRefDto(
        a: PlaneRefDto.fromJson(json['a'] as Map<String, dynamic>),
        b: PlaneRefDto.fromJson(json['b'] as Map<String, dynamic>),
        bOccurrenceId: json['b_occurrence_id'] as String?,
      );

  Map<String, dynamic> toJson() => {
        'a': a.toJson(),
        'b': b.toJson(),
        if (bOccurrenceId != null) 'b_occurrence_id': bOccurrenceId,
      };
}

/// The Assembly tree's own Mates list - what
/// [DocumentApiClient.listMates] returns, one entry per `app.document.
/// models.Mate`.
/// `POST .../component-patterns/{id}/dissolve`'s response: the occurrences the copies became, and old copy segment -> new id.
class DissolvedPatternDto {
  final List<OccurrenceDto> occurrences;
  final Map<String, String> renamed;

  const DissolvedPatternDto({required this.occurrences, required this.renamed});

  factory DissolvedPatternDto.fromJson(Map<String, dynamic> json) => DissolvedPatternDto(
        occurrences: (json['occurrences'] as List).map((o) => OccurrenceDto.fromJson(o as Map<String, dynamic>)).toList(),
        renamed: (json['renamed'] as Map<String, dynamic>).map((k, v) => MapEntry(k, v as String)),
      );
}

class MateDto {
  final String id;
  final String type;
  final List<MateEntityRefDto> references;
  final double? value;
  final bool flipped;
  final bool suppressed;

  /// Test report item 4: `Mate.allow_rotation`'s own wire form - see that
  /// field's own backend docstring. Only meaningful for `type ==
  /// 'concentric'`, defaults `true` (free spin, every pre-existing Mate's
  /// actual solved behavior) so older sessions/tests omitting this key keep
  /// working unchanged.
  final bool allowRotation;

  /// The branch ("root") the mate stands for (`docs/mate-solution-choice-plan.md`): [alignment] is `'aligned'` /
  /// `'anti_aligned'` (whether the two directions point the same way), [secondaryFlip] the second binary choice (the side of a
  /// distance, the spin half-turn of a locked concentric, an angle's supplement). `null` = Closest, not resolved yet (a legacy
  /// file, or a field the mate's geometry does not use). [flipped] is their deprecated single-flag form, kept in step.
  final String? alignment;
  final bool? secondaryFlip;

  /// A limit mate (`limit_distance` mm / `limit_angle` degrees): the measured value stays within [limitMin, limitMax]; either may be null.
  final double? limitMin;
  final double? limitMax;

  /// A limit mate: the measured value at the stored poses.
  final double? limitValue;

  /// `'ok'`, `'near'` or `'broken'` (computed by the backend at every listing, never stored): a broken mate's residual at the
  /// stored poses is above tolerance (a pattern edit it could not follow, a part edited under it ...), its limit is outside its
  /// range, or a reference no longer resolves. `'near'` (B1): the mates over-define the parts and disagree by a hair (within
  /// 0.01 mm at the far end of the parts and 1e-4 rad): see [statusResidualMm] / [statusResidualDeg]. Older backends omit it: `'ok'`.
  final String status;

  /// A `near` mate's miss: millimetres (at the far end of its parts) and degrees. Null for every other status.
  final double? statusResidualMm;
  final double? statusResidualDeg;

  bool get isBroken => status == 'broken';
  bool get isNear => status == 'near';

  /// N1d (`docs/mates-storage-sessions-plan-2026-11-12.md`, "N1b results"): what the backend says about this mate's references.
  /// Paths read `references[0].subshape_ref`, `references[1].midplane.b.face_ref` ...; [referenceReasons] maps a path to a reason code.
  /// [lostReferences] (face gone / ambiguous: the mate is `broken`, nothing to confirm), [movedReferences] (bound on weak evidence: the mate
  /// is [held]), [followedReferences] (re-found after an edit: the backend says so ONCE, see `MateFollowedNotes`). An older backend sends
  /// none of these, and they all read as empty / `false`.
  final List<String> lostReferences;
  final List<String> movedReferences;
  final List<String> followedReferences;
  final Map<String, String> referenceReasons;

  /// `true`: out of every solve until `PATCH .../mates/{id} {"confirm_references": true}`. Never `true` together with [lostReferences].
  final bool held;

  /// Whether the backend sent any of the N1b fields (it always sends `held`): `false` for an older backend.
  final bool hasReferenceState;

  bool get hasLostReference => lostReferences.isNotEmpty;

  /// Held and needing a Confirm: a lost mate has nothing to confirm, so it never counts.
  bool get needsConfirm => held && !hasLostReference;
  bool get hasFollowedReference => followedReferences.isNotEmpty;

  /// This mate with [followed] / [reasons] added to what the backend said (the client keeps a followed reference until it is dismissed).
  MateDto withFollowed(List<String> followed, Map<String, String> reasons) => MateDto(
        id: id,
        type: type,
        references: references,
        value: value,
        flipped: flipped,
        suppressed: suppressed,
        allowRotation: allowRotation,
        alignment: alignment,
        secondaryFlip: secondaryFlip,
        limitMin: limitMin,
        limitMax: limitMax,
        limitValue: limitValue,
        status: status,
        statusResidualMm: statusResidualMm,
        statusResidualDeg: statusResidualDeg,
        lostReferences: lostReferences,
        movedReferences: movedReferences,
        followedReferences: followed,
        referenceReasons: {...referenceReasons, ...reasons},
        held: held,
        hasReferenceState: hasReferenceState,
      );

  MateDto({
    required this.id,
    required this.type,
    required this.references,
    this.value,
    this.flipped = false,
    this.suppressed = false,
    this.allowRotation = true,
    this.alignment,
    this.secondaryFlip,
    this.limitMin,
    this.limitMax,
    this.limitValue,
    this.status = 'ok',
    this.statusResidualMm,
    this.statusResidualDeg,
    this.lostReferences = const [],
    this.movedReferences = const [],
    this.followedReferences = const [],
    this.referenceReasons = const {},
    this.held = false,
    this.hasReferenceState = false,
  });

  factory MateDto.fromJson(Map<String, dynamic> json) => MateDto(
        id: json['id'] as String,
        type: json['type'] as String,
        references: (json['references'] as List)
            .map((r) => MateEntityRefDto.fromJson(r as Map<String, dynamic>))
            .toList(),
        value: (json['value'] as num?)?.toDouble(),
        flipped: json['flipped'] as bool? ?? false,
        suppressed: json['suppressed'] as bool? ?? false,
        allowRotation: json['allow_rotation'] as bool? ?? true,
        alignment: json['alignment'] as String?,
        secondaryFlip: json['secondary_flip'] as bool?,
        limitMin: (json['limit_min'] as num?)?.toDouble(),
        limitMax: (json['limit_max'] as num?)?.toDouble(),
        limitValue: (json['limit_value'] as num?)?.toDouble(),
        status: json['status'] as String? ?? 'ok',
        statusResidualMm: (json['status_residual_mm'] as num?)?.toDouble(),
        statusResidualDeg: (json['status_residual_deg'] as num?)?.toDouble(),
        lostReferences: _stringList(json['lost_references']),
        movedReferences: _stringList(json['moved_references']),
        followedReferences: _stringList(json['followed_references']),
        referenceReasons: _stringMap(json['reference_reasons']),
        held: json['held'] as bool? ?? false,
        hasReferenceState: const ['lost_references', 'moved_references', 'followed_references', 'reference_reasons', 'held']
            .any(json.containsKey),
      );

  static List<String> _stringList(Object? raw) => raw is List ? [for (final p in raw) p.toString()] : const [];

  static Map<String, String> _stringMap(Object? raw) =>
      raw is Map ? {for (final e in raw.entries) e.key.toString(): e.value.toString()} : const {};
}

/// One occurrence a mate preview moves: [MateSolvePreviewDto.members].
class MateSolvePreviewMemberDto {
  final String occurrenceId;
  final RigidTransformDto transform;

  const MateSolvePreviewMemberDto({required this.occurrenceId, required this.transform});

  factory MateSolvePreviewMemberDto.fromJson(Map<String, dynamic> json) => MateSolvePreviewMemberDto(
        occurrenceId: json['occurrence_id'] as String,
        transform: RigidTransformDto.fromJson(json['transform'] as Map<String, dynamic>),
      );
}

/// Test report item 3 (New Mate ghost preview):
/// [DocumentApiClient.previewMateSolve]'s own response shape -
/// `app.document.schemas.MateSolvePreviewResponse`. [transform] is `null`
/// whenever [converged] is `false`. [members] lists every occurrence the
/// preview moves - the driven one first, then each follower that changed -
/// so the ghost shows what Confirm will store (empty when not converged, and
/// for a backend that predates the field).
///
/// Phase 2b: when the new mate only fits if earlier mates the program chose
/// (those whose branch was "Closest") move to their other side or
/// orientation, [branchChanges] lists them (the ghost already shows that
/// placement) and Confirm must send exactly these back
/// ([DocumentApiClient.createMate] / [DocumentApiClient.updateMate]
/// `branchChanges`). [blockedBy] names mates the user set that stand in the
/// way and [conflicting] mates that genuinely conflict; both leave the
/// preview unconverged. Empty for a backend that predates the fields.
class MateSolvePreviewDto {
  final bool converged;
  final RigidTransformDto? transform;
  final List<MateSolvePreviewMemberDto> members;
  final List<BranchChangeDto> branchChanges;
  final List<String> blockedBy;
  final List<String> conflicting;

  /// Phase 3: the branch fields that mean something for the picked geometry (`alignment`, `secondary_flip`) - the panel shows
  /// exactly these controls; [resolved] is the branch the ghost shows (a value for each control, `null` for the rest);
  /// [alternatives] every converging combination of the new mate's controls, nearest first (what "Next solution" steps through).
  final List<String> controls;
  final MateBranchValuesDto? resolved;
  final List<MateSolveAlternativeDto> alternatives;

  /// A gear / rack and pinion / screw mate: the ratio, travel per turn or lead the mate would be made with (the typed one, or the one the
  /// backend read from the parts' gear features); null for every other mate.
  final double? couplerValue;

  /// A limit mate preview: the measured value (mm / degrees) at the current poses, to type a range against.
  final double? limitValue;

  /// M1.1: the preview ran out of its time budget, so [alternatives], [branchChanges], [blockedBy] or [conflicting] may be incomplete (there may be
  /// more solutions). Not an error. A backend that predates the field omits it: read as `false`.
  final bool budgetExhausted;

  /// M4: the type the two picks suggest (`coincident`, `concentric`, `peg_in_hole`), answered only to a `type: "auto"` request
  /// ([suggestionAnswered]); `null` = no suggestion (the rest of the answer is then `converged: false`). With a suggestion the rest of
  /// the answer is the preview of that type. A backend that predates M4 never sends it.
  final String? suggestedType;

  /// M4: the answer carried `suggested_type` at all (it was asked for with `type: "auto"`, and the backend knows the rule).
  final bool suggestionAnswered;

  /// M4.1: the distance the preview was solved with when it was asked to measure (`measureValue`, a Distance with no value): the two picks
  /// as far apart as they are now, in mm. `null` when they cannot be measured, or the request did not ask ([measureAnswered]).
  final double? measuredValue;
  final bool measureAnswered;

  const MateSolvePreviewDto({
    required this.converged,
    this.transform,
    this.members = const [],
    this.branchChanges = const [],
    this.blockedBy = const [],
    this.conflicting = const [],
    this.controls = const [],
    this.resolved,
    this.alternatives = const [],
    this.couplerValue,
    this.limitValue,
    this.budgetExhausted = false,
    this.suggestedType,
    this.suggestionAnswered = false,
    this.measuredValue,
    this.measureAnswered = false,
  });

  factory MateSolvePreviewDto.fromJson(Map<String, dynamic> json) => MateSolvePreviewDto(
        converged: json['converged'] as bool,
        transform: json['transform'] == null
            ? null
            : RigidTransformDto.fromJson(json['transform'] as Map<String, dynamic>),
        members: [
          for (final m in (json['members'] as List<dynamic>? ?? const []))
            MateSolvePreviewMemberDto.fromJson(m as Map<String, dynamic>),
        ],
        branchChanges: [
          for (final c in (json['branch_changes'] as List<dynamic>? ?? const []))
            BranchChangeDto.fromJson(c as Map<String, dynamic>),
        ],
        blockedBy: [for (final id in (json['blocked_by'] as List<dynamic>? ?? const [])) id as String],
        conflicting: [for (final id in (json['conflicting'] as List<dynamic>? ?? const [])) id as String],
        controls: [for (final c in (json['controls'] as List<dynamic>? ?? const [])) c as String],
        resolved: json['resolved'] == null
            ? null
            : MateBranchValuesDto.fromJson(json['resolved'] as Map<String, dynamic>),
        alternatives: [
          for (final a in (json['alternatives'] as List<dynamic>? ?? const []))
            MateSolveAlternativeDto.fromJson(a as Map<String, dynamic>),
        ],
        couplerValue: (json['coupler_value'] as num?)?.toDouble(),
        limitValue: (json['limit_value'] as num?)?.toDouble(),
        budgetExhausted: json['budget_exhausted'] == true,
        suggestedType: json['suggested_type'] as String?,
        suggestionAnswered: json.containsKey('suggested_type'),
        measuredValue: (json['measured_value'] as num?)?.toDouble(),
        measureAnswered: json.containsKey('measured_value'),
      );
}

/// A mate's branch as the wire carries it (`MateBranchValues`): [alignment] `aligned` / `anti_aligned`, [secondaryFlip] the
/// DISTANCE side / locked-CONCENTRIC half-turn / ANGLE supplement; `null` = not applicable (or Closest).
class MateBranchValuesDto {
  final String? alignment;
  final bool? secondaryFlip;

  const MateBranchValuesDto({this.alignment, this.secondaryFlip});

  factory MateBranchValuesDto.fromJson(Map<String, dynamic> json) =>
      MateBranchValuesDto(alignment: json['alignment'] as String?, secondaryFlip: json['secondary_flip'] as bool?);
}

/// One converged combination of the new mate's branch fields (`MateSolveAlternative`): the values that produce it, the members it
/// moves (the driven one first) and [movementCost] (only the order matters).
class MateSolveAlternativeDto {
  final String? alignment;
  final bool? secondaryFlip;
  final List<MateSolvePreviewMemberDto> members;
  final double movementCost;

  const MateSolveAlternativeDto({this.alignment, this.secondaryFlip, this.members = const [], this.movementCost = 0});

  factory MateSolveAlternativeDto.fromJson(Map<String, dynamic> json) => MateSolveAlternativeDto(
        alignment: json['alignment'] as String?,
        secondaryFlip: json['secondary_flip'] as bool?,
        members: [
          for (final m in (json['members'] as List<dynamic>? ?? const []))
            MateSolvePreviewMemberDto.fromJson(m as Map<String, dynamic>),
        ],
        movementCost: (json['movement_cost'] as num?)?.toDouble() ?? 0,
      );
}

/// One earlier mate a new or edited mate needs on its other branch
/// (`app.document.schemas.BranchChangeResponse`): [field] (`alignment` /
/// `secondary_flip`) goes from [from] to [to] (a `String` for `alignment`,
/// a `bool` for `secondary_flip`).
class BranchChangeDto {
  final String mateId;
  final String field;
  final Object from;
  final Object to;

  const BranchChangeDto({required this.mateId, required this.field, required this.from, required this.to});

  factory BranchChangeDto.fromJson(Map<String, dynamic> json) => BranchChangeDto(
        mateId: json['mate_id'] as String,
        field: json['field'] as String,
        from: json['from'] as Object,
        to: json['to'] as Object,
      );

  /// The confirmed form sent back (`BranchChangeRequest`): no `from`.
  Map<String, dynamic> toJson() => {'mate_id': mateId, 'field': field, 'to': to};
}

/// Request body of `POST /document/parts/{part_id}/occurrences/{occurrence_id}/mate-motion`
/// (`docs/constrained-drag-implementation-plan.md` §3; the occurrence in the
/// path is the GRABBED one).
class MateMotionRequestDto {
  /// Wanted pose of the grabbed occurrence; `null` = its stored pose (the grab-time anchor).
  final RigidTransformDto? transform;

  /// Lever arm in mm; `null` lets the backend use the occurrence's bounding radius.
  final double? leverArm;

  /// `true` also persists the solved group atomically (one undo unit). Only on release.
  final bool commit;

  /// Warm start: the poses the client last accepted for the members (see backend `MateMotionRequest.reference`).
  final List<MateMotionMemberDto>? reference;

  /// `false` = the client already holds this group's `constraint_model` (static during a drag): the answer omits it.
  final bool includeConstraintModel;

  const MateMotionRequestDto({
    this.transform,
    this.leverArm,
    this.commit = false,
    this.reference,
    this.includeConstraintModel = true,
  });

  Map<String, dynamic> toJson() => {
        'transform': transform?.toJson(),
        if (leverArm != null) 'lever_arm': leverArm,
        'commit': commit,
        if (!includeConstraintModel) 'include_constraint_model': false,
        if (reference != null)
          'reference': [
            for (final r in reference!) {'occurrence_id': r.occurrenceId, 'transform': r.transform.toJson()},
          ],
      };
}

/// One group member in a [MateMotionDto]: its nearest satisfying pose and its mobility.
class MateMotionMemberDto {
  final String occurrenceId;
  final RigidTransformDto transform;

  /// Rank of this member's 6-row block of the basis.
  final int mobility;

  const MateMotionMemberDto({required this.occurrenceId, required this.transform, required this.mobility});

  factory MateMotionMemberDto.fromJson(Map<String, dynamic> json) => MateMotionMemberDto(
        occurrenceId: json['occurrence_id'] as String,
        transform: RigidTransformDto.fromJson(json['transform'] as Map<String, dynamic>),
        mobility: (json['mobility'] as num).toInt(),
      );

  Map<String, dynamic> toJson() => {
        'occurrence_id': occurrenceId,
        'transform': transform.toJson(),
        'mobility': mobility,
      };
}

/// `chart` of a [MateMotionDto]: the twist convention and the lever arm the backend used.
class MateMotionChartDto {
  /// `se3_owner_frame` (the backend's `apply_delta`).
  final String kind;

  /// `L` in mm - the projector must always use this echoed value.
  final double leverArm;

  const MateMotionChartDto({required this.kind, required this.leverArm});

  factory MateMotionChartDto.fromJson(Map<String, dynamic> json) => MateMotionChartDto(
        kind: json['kind'] as String,
        leverArm: (json['lever_arm'] as num).toDouble(),
      );

  Map<String, dynamic> toJson() => {'kind': kind, 'lever_arm': leverArm};
}

/// `quality` of a [MateMotionDto]. Everything but the residual is nullable
/// (rank 0 has no sigmas; `max_step` is null on flat mates / orbits; a
/// non-converged answer carries only the residual).
class MateMotionQualityDto {
  final double? residualInf;
  final double? sigmaMin;
  final double? sigmaGap;
  final double? maxStep;

  /// Backend telemetry only - acceptance uses the client-measured jump.
  final double? jump;

  const MateMotionQualityDto({this.residualInf, this.sigmaMin, this.sigmaGap, this.maxStep, this.jump});

  static double? _n(Object? v) => (v as num?)?.toDouble();

  factory MateMotionQualityDto.fromJson(Map<String, dynamic> json) => MateMotionQualityDto(
        residualInf: _n(json['residual_inf']),
        sigmaMin: _n(json['sigma_min']),
        sigmaGap: _n(json['sigma_gap']),
        maxStep: _n(json['max_step']),
        jump: _n(json['jump']),
      );

  Map<String, dynamic> toJson() => {
        'residual_inf': residualInf,
        'sigma_min': sigmaMin,
        'sigma_gap': sigmaGap,
        'max_step': maxStep,
        'jump': jump,
      };
}

class MateMotionDiagnosticsDto {
  final double? solveMs;

  const MateMotionDiagnosticsDto({this.solveMs});

  factory MateMotionDiagnosticsDto.fromJson(Map<String, dynamic> json) =>
      MateMotionDiagnosticsDto(solveMs: (json['solve_ms'] as num?)?.toDouble());

  Map<String, dynamic> toJson() => {'solve_ms': solveMs};
}

/// Response of the `mate-motion` endpoint (contract §3).
///
/// `converged: false` carries NO basis / dof / members / chart: clients must
/// read that as "hold", never as "all free".
class MateMotionDto {
  final bool converged;

  /// GROUP dof (`6k − rank(J)`); null when not converged.
  final int? dof;

  /// `false` ⇒ no fixed occurrence / no link to the focused part's geometry; null when not converged.
  final bool? grounded;

  /// Grabbed member first; the order is the column order of [basis]. Empty when not converged.
  final List<MateMotionMemberDto> members;

  /// `dof` rows × `6·members` floats; null when not converged.
  final List<List<double>>? basis;

  final MateMotionChartDto? chart;
  final MateMotionQualityDto quality;
  final MateMotionDiagnosticsDto diagnostics;

  /// `true` only when the request had `commit: true` and the group was stored.
  final bool committed;

  /// The resolved mate geometry for the local nearest-point retraction (`docs/motion/projector-spec.md` §4b), kept as the
  /// raw JSON map (`LocalRetractor.tryParse` reads it); null when the backend sent none.
  final Map<String, dynamic>? constraintModel;

  const MateMotionDto({
    required this.converged,
    this.dof,
    this.grounded,
    this.members = const [],
    this.basis,
    this.chart,
    this.quality = const MateMotionQualityDto(),
    this.diagnostics = const MateMotionDiagnosticsDto(),
    this.committed = false,
    this.constraintModel,
  });

  factory MateMotionDto.fromJson(Map<String, dynamic> json) => MateMotionDto(
        converged: json['converged'] as bool,
        dof: (json['dof'] as num?)?.toInt(),
        grounded: json['grounded'] as bool?,
        members: ((json['members'] as List?) ?? const [])
            .map((m) => MateMotionMemberDto.fromJson(m as Map<String, dynamic>))
            .toList(),
        basis: (json['basis'] as List?)
            ?.map((row) => (row as List).map((v) => (v as num).toDouble()).toList())
            .toList(),
        chart: json['chart'] == null ? null : MateMotionChartDto.fromJson(json['chart'] as Map<String, dynamic>),
        quality: json['quality'] == null
            ? const MateMotionQualityDto()
            : MateMotionQualityDto.fromJson(json['quality'] as Map<String, dynamic>),
        diagnostics: json['diagnostics'] == null
            ? const MateMotionDiagnosticsDto()
            : MateMotionDiagnosticsDto.fromJson(json['diagnostics'] as Map<String, dynamic>),
        committed: json['committed'] as bool? ?? false,
        constraintModel: json['constraint_model'] as Map<String, dynamic>?,
      );

  Map<String, dynamic> toJson() => {
        'converged': converged,
        'dof': dof,
        'grounded': grounded,
        'members': members.map((m) => m.toJson()).toList(),
        'basis': basis,
        'chart': chart?.toJson(),
        'quality': quality.toJson(),
        'diagnostics': diagnostics.toJson(),
        'committed': committed,
        if (constraintModel != null) 'constraint_model': constraintModel,
      };
}

/// `GET /document/parts/{part_id}/assembly-mesh`'s full response - see
/// `DocumentApiClient.getAssemblyMesh`'s own doc comment for when to call
/// this and what it requires.
class AssemblyMeshDto {
  final List<AssemblyBodyGeometryDto> geometry;
  final List<AssemblyOccurrenceInstanceDto> instances;

  AssemblyMeshDto({required this.geometry, required this.instances});

  factory AssemblyMeshDto.fromJson(Map<String, dynamic> json) => AssemblyMeshDto(
        geometry: (json['geometry'] as List)
            .map((g) => AssemblyBodyGeometryDto.fromJson(g as Map<String, dynamic>))
            .toList(),
        instances: (json['instances'] as List)
            .map((i) => AssemblyOccurrenceInstanceDto.fromJson(i as Map<String, dynamic>))
            .toList(),
      );
}

/// Phase 7 (`docs/assembly-scope.md` §3 item 7): a [ComponentPatternDto]'s
/// circular axis - a free world-space origin + direction, reused verbatim
/// both directions (matching the backend's own `ComponentPatternAxisSchema`).
class ComponentPatternAxisDto {
  final List<double> origin;
  final List<double> direction;

  const ComponentPatternAxisDto({required this.origin, required this.direction});

  factory ComponentPatternAxisDto.fromJson(Map<String, dynamic> json) => ComponentPatternAxisDto(
        origin: (json['origin'] as List).map((v) => (v as num).toDouble()).toList(),
        direction: (json['direction'] as List).map((v) => (v as num).toDouble()).toList(),
      );

  Map<String, dynamic> toJson() => {'origin': origin, 'direction': direction};
}

/// The Assembly tree's own Component Patterns list - what
/// [DocumentApiClient.listComponentPatterns] returns, one entry per
/// `app.document.models.ComponentPattern`.
class ComponentPatternDto {
  final String id;
  final List<String> sourceOccurrenceIds;
  final String patternType;
  final List<double> direction;
  final int count;
  final double spacing;
  final bool reverse;
  // Bug report (assembly testing): the optional second direction - see the
  // backend's `app.document.models.ComponentPattern` doc comment on these
  // four fields.
  final List<double> direction2;
  final int count2;
  final double spacing2;
  final bool reverse2;
  final ComponentPatternAxisDto? axis;
  final int countAngular;
  final double angleTotal;
  final bool reverseAngular;
  // Phase 11 (`docs/assembly-scope.md` §6 `[9]`/`[10]`): round-tripped for
  // fidelity (an edit re-`PATCH`ing only the fields this client's own panel
  // exposes must not silently drop either of these), no dedicated panel UI
  // yet - the roadmap scopes that authoring surface separately.
  final List<int> skipIndices;
  final bool orientWithRotation;
  final bool suppressed;

  /// Only in the response of `PATCH .../component-patterns/{id}`: the mates the edit left unsatisfied (the edit is always stored;
  /// a mate on one of the pattern's copies that its part could not follow is left broken). Empty everywhere else.
  final List<String> brokenMateIds;

  const ComponentPatternDto({
    required this.id,
    required this.sourceOccurrenceIds,
    required this.patternType,
    required this.direction,
    this.count = 1,
    this.spacing = 0.0,
    this.reverse = false,
    this.direction2 = const [0.0, 1.0, 0.0],
    this.count2 = 1,
    this.spacing2 = 0.0,
    this.reverse2 = false,
    this.axis,
    this.countAngular = 1,
    this.angleTotal = 360.0,
    this.reverseAngular = false,
    this.skipIndices = const [],
    this.orientWithRotation = true,
    this.suppressed = false,
    this.brokenMateIds = const [],
  });

  factory ComponentPatternDto.fromJson(Map<String, dynamic> json) => ComponentPatternDto(
        id: json['id'] as String,
        sourceOccurrenceIds: (json['source_occurrence_ids'] as List).cast<String>(),
        patternType: json['pattern_type'] as String,
        direction: (json['direction'] as List).map((v) => (v as num).toDouble()).toList(),
        count: json['count'] as int? ?? 1,
        spacing: (json['spacing'] as num?)?.toDouble() ?? 0.0,
        reverse: json['reverse'] as bool? ?? false,
        direction2: json['direction_2'] == null
            ? const [0.0, 1.0, 0.0]
            : (json['direction_2'] as List).map((v) => (v as num).toDouble()).toList(),
        count2: json['count_2'] as int? ?? 1,
        spacing2: (json['spacing_2'] as num?)?.toDouble() ?? 0.0,
        reverse2: json['reverse_2'] as bool? ?? false,
        axis: json['axis'] == null
            ? null
            : ComponentPatternAxisDto.fromJson(json['axis'] as Map<String, dynamic>),
        countAngular: json['count_angular'] as int? ?? 1,
        angleTotal: (json['angle_total'] as num?)?.toDouble() ?? 360.0,
        reverseAngular: json['reverse_angular'] as bool? ?? false,
        skipIndices: (json['skip_indices'] as List?)?.cast<int>() ?? const [],
        orientWithRotation: json['orient_with_rotation'] as bool? ?? true,
        suppressed: json['suppressed'] as bool? ?? false,
        brokenMateIds: (json['broken_mate_ids'] as List?)?.cast<String>() ?? const [],
      );
}

/// Sectioning Tool: one entry of `POST .../section-preview`'s response
/// array - the wire counterpart to the backend's own per-body section
/// result (`app.document.section`, `preview_section` in `router.py`).
/// [mesh] is the exact same shape [BodyMeshDto.mesh] already is (the
/// backend's own contract: "the exact same shape `GET /mesh` already
/// returns per body"), so every existing mesh-rendering helper in
/// `mesh_geometry.dart` already knows how to consume it unmodified.
/// [cutFaceIds] is the subset of [mesh]'s own `faceIds` values that are
/// newly-created cut-cap faces - `PartViewport` renders triangles whose
/// `faceIds` entry is in this set with a visually distinct material from
/// the rest of the body, the standard CAD section-view convention.
/// Assembly-testing bug fix: one Body to section - `occurrenceId` (`''` for
/// the currently-open Part's own root content, non-empty for a placed
/// Occurrence's own target Part, mirroring [MeasureEntityRefDto]'s
/// identical convention) plus the `bodyId` itself. Previously
/// `DocumentApiClient.sectionPreview` sent bare Body id strings only,
/// always resolved against the URL's own `partId` - an assembly container
/// Part with no local bodies of its own always had nothing to section.
class SectionBodyTargetDto {
  final String occurrenceId;
  final String bodyId;

  const SectionBodyTargetDto({this.occurrenceId = '', required this.bodyId});

  Map<String, dynamic> toJson() => {'occurrence_id': occurrenceId, 'body_id': bodyId};
}

class SectionPreviewResultDto {
  /// Assembly-testing bug fix: which placed Occurrence this trimmed Body
  /// came from (`''` for the currently-open Part's own root content) -
  /// needed because the *same* [bodyId] can legitimately appear more than
  /// once in one response (two Occurrences placing the same Part
  /// definition, each independently trimmed after being placed at its own
  /// world position).
  final String occurrenceId;
  final String bodyId;
  final MeshDto mesh;
  final Set<int> cutFaceIds;

  SectionPreviewResultDto({
    this.occurrenceId = '',
    required this.bodyId,
    required this.mesh,
    required this.cutFaceIds,
  });

  factory SectionPreviewResultDto.fromJson(Map<String, dynamic> json) => SectionPreviewResultDto(
        occurrenceId: json['occurrence_id'] as String? ?? '',
        bodyId: json['body_id'] as String,
        mesh: MeshDto.fromJson(json['mesh'] as Map<String, dynamic>),
        cutFaceIds: (json['cut_face_ids'] as List? ?? const []).map((v) => v as int).toSet(),
      );
}

/// What a cascade delete actually removed - both the Features and the
/// Sketches each deleted SketchFeature owned - so a caller can confirm the
/// backend's view matches what it asked for, even though the client
/// re-fetches the Feature list afterward rather than trusting this alone.
class CascadeDeleteResultDto {
  final List<String> deletedFeatureIds;
  final List<String> deletedSketchIds;

  CascadeDeleteResultDto({required this.deletedFeatureIds, required this.deletedSketchIds});

  factory CascadeDeleteResultDto.fromJson(Map<String, dynamic> json) => CascadeDeleteResultDto(
        deletedFeatureIds: (json['deleted_feature_ids'] as List).cast<String>(),
        deletedSketchIds: (json['deleted_sketch_ids'] as List).cast<String>(),
      );
}

/// LOD Phase 2 (`docs/lod-strategy/02-phase2-design.md` SS4): returned
/// immediately by a job-mode create endpoint - mirrors the backend's
/// `JobCreateResponse`. The build itself hasn't started resolving yet when
/// this comes back; poll [DocumentApiClient.getJobStatus] with [jobId] for
/// the eventual outcome.
class JobCreateDto {
  final String jobId;
  final String status;

  JobCreateDto({required this.jobId, required this.status});

  factory JobCreateDto.fromJson(Map<String, dynamic> json) =>
      JobCreateDto(jobId: json['job_id'] as String, status: json['status'] as String);
}

/// `GET /parts/{part_id}/jobs/{job_id}` - mirrors the backend's
/// `JobStatusResponse`. [status] is one of `'running'`/`'succeeded'`/
/// `'failed'`/`'cancelled'`. [result] is only ever set once [status] ==
/// `'succeeded'`, and parses via the same [FeatureDto.fromJson] every
/// synchronous create endpoint's own response already does (the backend's
/// `BevelPairFeatureResponse`/`PlanetaryGearFeatureResponse` share
/// [FeatureDto]'s shape - `app.document.router.get_job_status`'s own
/// docstring). [error] is only ever set once [status] == `'failed'`, the
/// same structured `{"type": ..., "detail": ...}` map every other domain
/// error in this backend uses.
class JobStatusDto {
  final String jobId;
  final String status;
  final FeatureDto? result;
  final Map<String, dynamic>? error;

  JobStatusDto({required this.jobId, required this.status, this.result, this.error});

  factory JobStatusDto.fromJson(Map<String, dynamic> json) => JobStatusDto(
        jobId: json['job_id'] as String,
        status: json['status'] as String,
        result: json['result'] != null ? FeatureDto.fromJson(json['result'] as Map<String, dynamic>) : null,
        error: (json['error'] as Map?)?.cast<String, dynamic>(),
      );
}

/// `POST /parts/{part_id}/jobs/{job_id}/cancel` - mirrors the backend's
/// `JobCancelResponse`. [status] may still read `'running'` immediately
/// after this call returns (the kill request was issued, but the
/// background build thread hasn't necessarily noticed and finished yet) -
/// poll [DocumentApiClient.getJobStatus] to observe the actual transition
/// to `'cancelled'`.
class JobCancelDto {
  final String jobId;
  final String status;

  JobCancelDto({required this.jobId, required this.status});

  factory JobCancelDto.fromJson(Map<String, dynamic> json) =>
      JobCancelDto(jobId: json['job_id'] as String, status: json['status'] as String);
}

/// AI Modelling workstream 5's `POST /document/parts/{part_id}/ai-plan/
/// validate` response - one entry per plan step
/// (`backend/app/document/ai_plan_schemas.py`'s `StepResult`). [error] is
/// always a structured `{"type": "...", ...}` map on failure (never a bare
/// string), matching every other domain error in this backend.
class AiPlanStepResultDto {
  final String localId;
  final bool ok;
  final List<String> warnings;
  final Map<String, dynamic>? error;

  /// Workstream 4: only present (and only meaningful) on a successful
  /// `fillet`/`chamfer` step - the real Body edges its `EdgeSelector`
  /// resolved to, with each [SubShapeRefDto.bodyId] holding the plan's own
  /// `edges.of` local_id (plus any `#N` multi-solid suffix), never a real
  /// Body id - `PlanTranslator` substitutes the real id at the point of
  /// use. This is the *only* way the client can ever get concrete edge
  /// refs for a Fillet/Chamfer step (the selector heuristics need real
  /// OCCT topology, never available client-side) - see `StepResult.
  /// resolved_edges`'s own doc comment in `ai_plan_schemas.py`.
  final List<SubShapeRefDto>? resolvedEdges;

  /// Fix 3b from `02-scoping-conversation.md`'s own real end-to-end
  /// exercise: only present (and only meaningful) on a successful
  /// `extrude`/`revolve`/`sweep` step - the real number of holes its
  /// selected profile(s) carry, sourced from the backend's own
  /// `detect_profile` during dry-run resolution (see `StepResult.
  /// hole_count`'s own doc comment in `ai_plan_schemas.py`) - real backend
  /// truth, never a client-side geometric guess.
  final int? holeCount;

  /// Assembly support Phase 14 (`docs/assembly-scope.md` §6 `[3]`): only
  /// present (and only meaningful) on a successful `mate` step that used
  /// `edge_selector` on at least one of its two `references` - exactly 2
  /// entries in the same order as the step's own `references`, `null` for
  /// whichever side (if either) didn't use a selector (send that side's own
  /// `subshape_ref` unchanged - see `PlanTranslator`'s own use of this
  /// field). Unlike [resolvedEdges]' own `bodyId`-is-a-local_id indirection,
  /// each entry's `bodyId` here already matches the step's own
  /// `references[i].subshapeRef.bodyId` verbatim - a Mate reference has no
  /// `edges.of`-style separate body-producing-step field to resolve
  /// through, so only `index` needs substituting at the point of use.
  final List<SubShapeRefDto?>? resolvedMateReferences;

  /// Only present (and only meaningful) on a successful `shell` step - the
  /// real Body faces its `faces_to_remove` world-axis selector resolved to,
  /// with each [SubShapeRefDto.bodyId] holding the plan's own `body_of`
  /// local_id (plus any `#N` multi-solid suffix), never a real Body id -
  /// `PlanTranslator` substitutes the real id at the point of use, the same
  /// [resolvedEdges] indirection reused for the same reason (no face-
  /// selector heuristic is resolvable client-side either). See `StepResult.
  /// resolved_faces`'s own doc comment in `ai_plan_schemas.py`.
  final List<SubShapeRefDto>? resolvedFaces;

  /// Only on a successful `fabrication` step: members, mass, cut list and loose ends, which are no fault in it.
  final List<String> report;

  AiPlanStepResultDto({
    required this.localId,
    required this.ok,
    required this.warnings,
    this.report = const [],
    this.error,
    this.resolvedEdges,
    this.holeCount,
    this.resolvedMateReferences,
    this.resolvedFaces,
  });

  factory AiPlanStepResultDto.fromJson(Map<String, dynamic> json) => AiPlanStepResultDto(
        localId: json['local_id'] as String,
        ok: json['ok'] as bool,
        warnings: (json['warnings'] as List? ?? const []).cast<String>(),
        report: (json['report'] as List? ?? const []).cast<String>(),
        error: json['error'] as Map<String, dynamic>?,
        resolvedEdges: (json['resolved_edges'] as List?)
            ?.map((e) => SubShapeRefDto.fromJson(e as Map<String, dynamic>))
            .toList(),
        holeCount: json['hole_count'] as int?,
        resolvedMateReferences: (json['resolved_mate_references'] as List?)
            ?.map((e) => e == null ? null : SubShapeRefDto.fromJson(e as Map<String, dynamic>))
            .toList(),
        resolvedFaces: (json['resolved_faces'] as List?)
            ?.map((e) => SubShapeRefDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

/// `PlanValidateResponse` (`backend/app/document/ai_plan_schemas.py`).
class AiPlanValidateResultDto {
  final List<AiPlanStepResultDto> results;

  AiPlanValidateResultDto({required this.results});

  factory AiPlanValidateResultDto.fromJson(Map<String, dynamic> json) => AiPlanValidateResultDto(
        results: (json['results'] as List).map((r) => AiPlanStepResultDto.fromJson(r as Map<String, dynamic>)).toList(),
      );
}

/// What `POST /document/import/native` hands back once the full-replace
/// native-file import succeeds - the freshly-imported Document's id and
/// every Part id now in it. This app has no "pick an existing Part" UI (see
/// `PartScreen`'s own doc comment - a single Part is always created on
/// startup), so a native Open just points the current screen at
/// [partIds].first.
class NativeImportResultDto {
  final String documentId;
  final List<String> partIds;

  NativeImportResultDto({required this.documentId, required this.partIds});

  factory NativeImportResultDto.fromJson(Map<String, dynamic> json) => NativeImportResultDto(
        documentId: json['document_id'] as String,
        partIds: (json['part_ids'] as List).cast<String>(),
      );
}

/// `docs/gear-design/08-entry-screen-and-preview.md`: the wire counterpart
/// to the backend's `GearPreviewResponse` - [outlinePoints] is the full 2D
/// tooth-outline polyline (local frame, centred on the origin) the live
/// preview canvas draws directly; the rest are the reference-circle
/// overlay's own numbers. [pitchRadius]/[baseRadius]/[addendumRadius]/
/// [dedendumRadius]/[outerRadius] are only non-null for `gearKind`
/// `"external"`/`"internal"`; [pitchLineY]/[addendumLineY]/[dedendumLineY]/
/// [rackLength] only for `"rack"` - see the backend response's own doc
/// comment for why a rack has lines, not circles. [warnings] carries every
/// non-blocking `gear_math` validation (e.g. undercut risk) per
/// `00-conventions.md`'s validation-banner convention - a parameter
/// combination with no valid geometry at all is a 422 [ApiException]
/// instead, never a response with [warnings] set.
/// `docs/gear-design/08-entry-screen-and-preview.md`'s "Chain/planetary/
/// bevel-pair preview" extension - the wire counterpart to the backend's
/// `GearPreviewMember`. One physical member's own tooth outline (already
/// translated/rotated by the backend into the chain/assembly's shared 2D
/// frame - no client-side transform needed, same "don't duplicate the
/// math client-side" point [GearPreviewDto.outlinePoints] already follows)
/// plus its reference-circle numbers.
class GearPreviewMemberDto {
  final int stageIndex;
  final String label;
  final String memberType;
  final String? groupId;
  final String? displayColor;
  final List<double> center;
  final List<List<double>> outlinePoints;
  final double? pitchRadius;
  final double? baseRadius;
  final double? addendumRadius;
  final double? dedendumRadius;
  final double? outerRadius;

  GearPreviewMemberDto({
    required this.stageIndex,
    required this.label,
    required this.memberType,
    this.groupId,
    this.displayColor,
    required this.center,
    required this.outlinePoints,
    this.pitchRadius,
    this.baseRadius,
    this.addendumRadius,
    this.dedendumRadius,
    this.outerRadius,
  });

  factory GearPreviewMemberDto.fromJson(Map<String, dynamic> json) => GearPreviewMemberDto(
        stageIndex: json['stage_index'] as int,
        label: json['label'] as String,
        memberType: json['member_type'] as String,
        groupId: json['group_id'] as String?,
        displayColor: json['display_color'] as String?,
        center: (json['center'] as List).map((v) => (v as num).toDouble()).toList(),
        outlinePoints: (json['outline_points'] as List)
            .map((p) => (p as List).map((v) => (v as num).toDouble()).toList())
            .toList(),
        pitchRadius: (json['pitch_radius'] as num?)?.toDouble(),
        baseRadius: (json['base_radius'] as num?)?.toDouble(),
        addendumRadius: (json['addendum_radius'] as num?)?.toDouble(),
        dedendumRadius: (json['dedendum_radius'] as num?)?.toDouble(),
        outerRadius: (json['outer_radius'] as num?)?.toDouble(),
      );
}

/// The wire counterpart to the backend's `GearPreviewInterferenceFinding`
/// (`app.document.gear_chain_math.InterferenceFinding`'s own wire shape) -
/// `05-gear-chain-and-planetary.md`'s topology-split interference check.
class GearPreviewInterferenceFindingDto {
  final int stageIndexA;
  final String memberLabelA;
  final int stageIndexB;
  final String memberLabelB;
  final double gap;
  final String kind; // "overlap" | "clearance"

  GearPreviewInterferenceFindingDto({
    required this.stageIndexA,
    required this.memberLabelA,
    required this.stageIndexB,
    required this.memberLabelB,
    required this.gap,
    required this.kind,
  });

  factory GearPreviewInterferenceFindingDto.fromJson(Map<String, dynamic> json) => GearPreviewInterferenceFindingDto(
        stageIndexA: json['stage_index_a'] as int,
        memberLabelA: json['member_label_a'] as String,
        stageIndexB: json['stage_index_b'] as int,
        memberLabelB: json['member_label_b'] as String,
        gap: (json['gap'] as num).toDouble(),
        kind: json['kind'] as String,
      );
}

/// The wire counterpart to the backend's `GearPreviewLink`
/// (`app.document.gear_chain_math.LinkRatio`'s own wire shape) - one
/// meshing relationship's overall-ratio/rotation-direction summary.
/// [kind] is `"mesh"` (an ordinary link between two adjacent stages) or
/// `"compound"` (a compound stage's own internal a->b transition, `05-
/// gear-chain-and-planetary.md`'s "never reverses" rule).
class GearPreviewLinkDto {
  final int fromStageIndex;
  final int toStageIndex;
  final String kind;
  final double? ratio;
  final bool reversesDirection;
  final double? linearMmPerRevolution;

  GearPreviewLinkDto({
    required this.fromStageIndex,
    required this.toStageIndex,
    required this.kind,
    this.ratio,
    required this.reversesDirection,
    this.linearMmPerRevolution,
  });

  factory GearPreviewLinkDto.fromJson(Map<String, dynamic> json) => GearPreviewLinkDto(
        fromStageIndex: json['from_stage_index'] as int,
        toStageIndex: json['to_stage_index'] as int,
        kind: json['kind'] as String,
        ratio: (json['ratio'] as num?)?.toDouble(),
        reversesDirection: json['reverses_direction'] as bool,
        linearMmPerRevolution: (json['linear_mm_per_revolution'] as num?)?.toDouble(),
      );
}

/// The wire counterpart to the backend's `GearPreviewChainResult` -
/// [GearPreviewDto.chain]'s own payload when `gearKind == 'chain'`.
class GearPreviewChainResultDto {
  final List<GearPreviewMemberDto> members;
  final List<GearPreviewInterferenceFindingDto> interferenceFindings;
  final List<GearPreviewLinkDto> links;
  final double? overallRatio;

  GearPreviewChainResultDto({
    required this.members,
    required this.interferenceFindings,
    required this.links,
    this.overallRatio,
  });

  factory GearPreviewChainResultDto.fromJson(Map<String, dynamic> json) => GearPreviewChainResultDto(
        members: (json['members'] as List)
            .map((m) => GearPreviewMemberDto.fromJson(m as Map<String, dynamic>))
            .toList(),
        interferenceFindings: (json['interference_findings'] as List)
            .map((f) => GearPreviewInterferenceFindingDto.fromJson(f as Map<String, dynamic>))
            .toList(),
        links: (json['links'] as List).map((l) => GearPreviewLinkDto.fromJson(l as Map<String, dynamic>)).toList(),
        overallRatio: (json['overall_ratio'] as num?)?.toDouble(),
      );
}

/// The wire counterpart to the backend's `GearPreviewPlanetaryResult` -
/// [GearPreviewDto.planetary]'s own payload when `gearKind == 'planetary'`.
class GearPreviewPlanetaryResultDto {
  final List<GearPreviewMemberDto> members;
  final double? sunToPlanetRatio;
  final double? planetToRingRatio;

  GearPreviewPlanetaryResultDto({required this.members, this.sunToPlanetRatio, this.planetToRingRatio});

  factory GearPreviewPlanetaryResultDto.fromJson(Map<String, dynamic> json) => GearPreviewPlanetaryResultDto(
        members: (json['members'] as List)
            .map((m) => GearPreviewMemberDto.fromJson(m as Map<String, dynamic>))
            .toList(),
        sunToPlanetRatio: (json['sun_to_planet_ratio'] as num?)?.toDouble(),
        planetToRingRatio: (json['planet_to_ring_ratio'] as num?)?.toDouble(),
      );
}

/// `docs/gear-design/10-bevel-gear.md`/`11-bevel-pair.md` - the wire
/// counterpart to the backend's `GearPreviewBevelMember`. **Not** a tooth
/// outline (a bevel tooth has no flat 2D cut profile at all - its flank is
/// a curved surface on a cone, per that doc's own "structurally unlike
/// every other gear type" framing) - [outlinePoints] is the standard
/// bevel-drafting axial cross-section envelope instead (symmetric about
/// the member's own axis), already positioned/rotated by the backend into
/// the shared preview frame: apex at the origin, axis along
/// [axisAngleDegrees] from local +x.
class GearPreviewBevelMemberDto {
  final String label;
  final double axisAngleDegrees;
  final List<List<double>> outlinePoints;
  final List<List<double>> pitchLine;
  final double pitchConeAngleDegrees;
  final double coneDistance;
  final double innerConeDistance;
  final double pitchRadius;
  final double faceWidth;

  /// The actual profile_shift this schematic was built with - for a
  /// standalone bevel gear, identical to what was sent; for a bevel pair
  /// member, the *resolved* value whenever the request left it null
  /// ("auto") - see the backend's `GearPreviewBevelMember.effective_
  /// profile_shift` docstring. Lets the Bevel Pair form show the live-
  /// computed number next to "Auto" instead of just the word alone.
  final double effectiveProfileShift;

  GearPreviewBevelMemberDto({
    required this.label,
    required this.axisAngleDegrees,
    required this.outlinePoints,
    required this.pitchLine,
    required this.pitchConeAngleDegrees,
    required this.coneDistance,
    required this.innerConeDistance,
    required this.pitchRadius,
    required this.faceWidth,
    required this.effectiveProfileShift,
  });

  factory GearPreviewBevelMemberDto.fromJson(Map<String, dynamic> json) => GearPreviewBevelMemberDto(
        label: json['label'] as String,
        axisAngleDegrees: (json['axis_angle_degrees'] as num).toDouble(),
        outlinePoints: (json['outline_points'] as List)
            .map((p) => (p as List).map((v) => (v as num).toDouble()).toList())
            .toList(),
        pitchLine: (json['pitch_line'] as List)
            .map((p) => (p as List).map((v) => (v as num).toDouble()).toList())
            .toList(),
        pitchConeAngleDegrees: (json['pitch_cone_angle_degrees'] as num).toDouble(),
        coneDistance: (json['cone_distance'] as num).toDouble(),
        innerConeDistance: (json['inner_cone_distance'] as num).toDouble(),
        pitchRadius: (json['pitch_radius'] as num).toDouble(),
        faceWidth: (json['face_width'] as num).toDouble(),
        effectiveProfileShift: (json['effective_profile_shift'] as num).toDouble(),
      );
}

/// The wire counterpart to the backend's `BevelPairMeshPreviewResult` - a
/// handful of consecutive teeth from each member, meshing as Tredgold's
/// virtual flat spur gears predict, for a "picture in picture" close-up
/// inset next to [GearPreviewBevelMemberDto]'s own axial cross-section
/// schematic (which never draws a real tooth). Both `*Teeth` lists are
/// already positioned into one shared local 2D frame ([center1]/[center2]
/// on the x-axis, tangent at the origin) - no gear math needed client-side,
/// just drawing the polygons.
class BevelPairMeshPreviewDto {
  final List<List<List<double>>> member1Teeth;
  final List<List<List<double>>> member2Teeth;
  final List<double> center1;
  final List<double> center2;
  final double pitchRadius1;
  final double pitchRadius2;

  BevelPairMeshPreviewDto({
    required this.member1Teeth,
    required this.member2Teeth,
    required this.center1,
    required this.center2,
    required this.pitchRadius1,
    required this.pitchRadius2,
  });

  factory BevelPairMeshPreviewDto.fromJson(Map<String, dynamic> json) => BevelPairMeshPreviewDto(
        member1Teeth: (json['member_1_teeth'] as List)
            .map((tooth) => (tooth as List).map((p) => (p as List).map((v) => (v as num).toDouble()).toList()).toList())
            .toList(),
        member2Teeth: (json['member_2_teeth'] as List)
            .map((tooth) => (tooth as List).map((p) => (p as List).map((v) => (v as num).toDouble()).toList()).toList())
            .toList(),
        center1: (json['center_1'] as List).map((v) => (v as num).toDouble()).toList(),
        center2: (json['center_2'] as List).map((v) => (v as num).toDouble()).toList(),
        pitchRadius1: (json['pitch_radius_1'] as num).toDouble(),
        pitchRadius2: (json['pitch_radius_2'] as num).toDouble(),
      );
}

/// The wire counterpart to the backend's `GearPreviewBevelPairResult` -
/// [GearPreviewDto.bevelPair]'s own payload when `gearKind == 'bevel_pair'`
/// - `11-bevel-pair.md`'s dual-axis apex-aligned pair, projected into 2D.
class GearPreviewBevelPairResultDto {
  final List<GearPreviewBevelMemberDto> members;
  final double shaftAngleDegrees;
  final BevelPairMeshPreviewDto meshPreview;

  GearPreviewBevelPairResultDto({
    required this.members,
    required this.shaftAngleDegrees,
    required this.meshPreview,
  });

  factory GearPreviewBevelPairResultDto.fromJson(Map<String, dynamic> json) => GearPreviewBevelPairResultDto(
        members: (json['members'] as List)
            .map((m) => GearPreviewBevelMemberDto.fromJson(m as Map<String, dynamic>))
            .toList(),
        shaftAngleDegrees: (json['shaft_angle_degrees'] as num).toDouble(),
        meshPreview: BevelPairMeshPreviewDto.fromJson(json['mesh_preview'] as Map<String, dynamic>),
      );
}

class GearPreviewDto {
  final String gearKind;
  final List<List<double>> outlinePoints;
  final double? pitchRadius;
  final double? baseRadius;
  final double? addendumRadius;
  final double? dedendumRadius;
  final double? outerRadius;
  final double? pitchLineY;
  final double? addendumLineY;
  final double? dedendumLineY;
  final double? rackLength;

  /// Populated only for `gearKind` `'external'`/`'internal'` - the
  /// *resolved* profile_shift (`app.document.gear.resolve_gear_profile_
  /// shift`), identical to what was sent when it was an explicit value, or
  /// the live-computed auto one when it was left null - same convention as
  /// [GearPreviewBevelMemberDto.effectiveProfileShift].
  final double? effectiveProfileShift;
  final List<String> warnings;
  final GearPreviewChainResultDto? chain;
  final GearPreviewPlanetaryResultDto? planetary;
  final GearPreviewBevelMemberDto? bevelGear;
  final GearPreviewBevelPairResultDto? bevelPair;

  GearPreviewDto({
    required this.gearKind,
    required this.outlinePoints,
    this.pitchRadius,
    this.baseRadius,
    this.addendumRadius,
    this.dedendumRadius,
    this.outerRadius,
    this.pitchLineY,
    this.addendumLineY,
    this.dedendumLineY,
    this.rackLength,
    this.effectiveProfileShift,
    this.warnings = const [],
    this.chain,
    this.planetary,
    this.bevelGear,
    this.bevelPair,
  });

  factory GearPreviewDto.fromJson(Map<String, dynamic> json) => GearPreviewDto(
        gearKind: json['gear_kind'] as String,
        outlinePoints: ((json['outline_points'] as List?) ?? const [])
            .map((p) => (p as List).map((v) => (v as num).toDouble()).toList())
            .toList(),
        pitchRadius: (json['pitch_radius'] as num?)?.toDouble(),
        baseRadius: (json['base_radius'] as num?)?.toDouble(),
        addendumRadius: (json['addendum_radius'] as num?)?.toDouble(),
        dedendumRadius: (json['dedendum_radius'] as num?)?.toDouble(),
        outerRadius: (json['outer_radius'] as num?)?.toDouble(),
        pitchLineY: (json['pitch_line_y'] as num?)?.toDouble(),
        addendumLineY: (json['addendum_line_y'] as num?)?.toDouble(),
        dedendumLineY: (json['dedendum_line_y'] as num?)?.toDouble(),
        rackLength: (json['rack_length'] as num?)?.toDouble(),
        effectiveProfileShift: (json['effective_profile_shift'] as num?)?.toDouble(),
        warnings: (json['warnings'] as List?)?.cast<String>() ?? const [],
        chain: json['chain'] == null ? null : GearPreviewChainResultDto.fromJson(json['chain'] as Map<String, dynamic>),
        planetary: json['planetary'] == null
            ? null
            : GearPreviewPlanetaryResultDto.fromJson(json['planetary'] as Map<String, dynamic>),
        bevelGear: json['bevel_gear'] == null
            ? null
            : GearPreviewBevelMemberDto.fromJson(json['bevel_gear'] as Map<String, dynamic>),
        bevelPair: json['bevel_pair'] == null
            ? null
            : GearPreviewBevelPairResultDto.fromJson(json['bevel_pair'] as Map<String, dynamic>),
      );
}

/// Request-side input for one `GearChainFeature`/preview stage's single
/// member (v1 UI scope: single-gear/rack stages only - no compound-station
/// UI yet, per `05-gear-chain-and-planetary.md`'s own "v1 UI creates
/// exactly one implicit group per chain" note; the backend's compound
/// fields are simply never sent). Mirrors the backend's
/// `GearChainMemberSpecSchema`.
class GearChainMemberInputDto {
  final String memberType; // "external" | "internal" | "rack"
  final String groupId;
  final int toothCount;
  final double faceWidth;
  final double? outerDiameter;

  const GearChainMemberInputDto({
    required this.memberType,
    required this.groupId,
    required this.toothCount,
    required this.faceWidth,
    this.outerDiameter,
  });

  Map<String, dynamic> toJson() => {
        'member_type': memberType,
        'group_id': groupId,
        'tooth_count': toothCount,
        'face_width': faceWidth,
        if (outerDiameter != null) 'outer_diameter': outerDiameter,
      };
}

/// Request-side input for one chain stage - mirrors the backend's
/// `GearChainStageSchema`, single-member only (see
/// [GearChainMemberInputDto]'s own doc comment).
class GearChainStageInputDto {
  final double turnAngleDegrees;
  final GearChainMemberInputDto member;

  const GearChainStageInputDto({this.turnAngleDegrees = 0.0, required this.member});

  Map<String, dynamic> toJson() => {'turn_angle_degrees': turnAngleDegrees, 'member': member.toJson()};
}

/// Request-side input for a chain's one implicit `GearGroup` (v1 UI scope -
/// see [GearChainMemberInputDto]'s own doc comment) - mirrors the
/// backend's `GearGroupSchema`.
class GearGroupInputDto {
  final String id;
  final double module;
  final double pressureAngleDegrees;
  final String? displayColor;

  const GearGroupInputDto({
    required this.id,
    required this.module,
    this.pressureAngleDegrees = 20.0,
    this.displayColor,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'module': module,
        'pressure_angle_degrees': pressureAngleDegrees,
        if (displayColor != null) 'display_color': displayColor,
      };
}

/// Thin wrapper over the backend's `/document` REST API - same shape and
/// conventions as [SketchApiClient], kept as a separate client rather than
/// merged into it because it talks to a different backend router
/// (app.document.router) with its own DTOs.
class DocumentApiClient {
  final http.Client _httpClient;

  /// D6 (#17, spec section 13): where a feature made now goes - see [InsertBeforeClient]. Set by the screen while a Part is rolled back.
  final InsertBeforeClient _insertAtBar;

  DocumentApiClient({http.Client? httpClient}) : this._(InsertBeforeClient(httpClient ?? http.Client()));

  DocumentApiClient._(InsertBeforeClient inner)
      : _insertAtBar = inner,
        _httpClient = inner;

  /// D6: which feature of a Part a new feature goes before (the first rolled-back one), asked for each request that makes a feature: null
  /// (or a null answer) appends, as before. Cleared with null.
  set insertBeforeProvider(String? Function(String partId)? provider) => _insertAtBar.provider = provider;

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        'X-API-Key': ApiConfig.apiKey,
        'X-Document-Session': ApiConfig.sessionId,
      };

  Uri _uri(String path) => Uri.parse('${ApiConfig.baseUrl}$path');

  Future<T> _send<T>(
    Future<http.Response> Function() request,
    T Function(dynamic decodedBody) onSuccess, {
    Duration? timeout,
  }) async {
    http.Response response;
    try {
      // See ApiConfig.documentRequestTimeout's own doc comment: every
      // /document call gets the long timeout, not just the ones that are
      // obviously heavy - a Part's cost is data-dependent (a complex Gear
      // Feature makes every later call against that same Part expensive
      // too, not just the call that created it). [timeout], when given,
      // overrides this for one specific call whose own worst-case cost is
      // categorically higher than the blanket default budgets for - see
      // ApiConfig.spiralBevelPairRequestTimeout's own doc comment for the
      // one caller that currently uses this.
      response = await request().timeout(timeout ?? ApiConfig.documentRequestTimeout);
    } on Exception catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      // LOD Phase 2 chunk 4: `statusCode` was never populated here (unlike
      // `sketch_api_client.dart`'s own identically-shaped `_send`, which
      // already passes it) - needed so a job-mode poll can tell a genuine
      // 404 (the job id is unknown to the server - see `_PartScreenState.
      // _pollJob`'s own doc comment) apart from a transient network error,
      // rather than polling forever against a job the server has already
      // forgotten.
      throw ApiException('Server returned ${response.statusCode}: ${_detailOf(response)}',
          statusCode: response.statusCode, detail: _structuredDetailOf(response));
    }
    return decodeOrUnreadable(response.body, onSuccess, name: 'DocumentApiClient', statusCode: response.statusCode);
  }

  /// What a caller is told when the server's answer cannot be read ([_send]).
  static const String unreadableAnswerMessage = ApiException.unreadableAnswerMessage;

  /// Same request/error handling as [_send], but for an endpoint whose
  /// success body is raw binary (STEP/STL/glb) rather than JSON -
  /// [http.Response.bodyBytes] instead of [_send]'s `jsonDecode(response.
  /// body)`, which would corrupt or throw on arbitrary binary content.
  Future<Uint8List> _sendBytes(Future<http.Response> Function() request) async =>
      (await _sendRaw(request)).bodyBytes;

  /// [_sendBytes] for a caller that also needs the response's headers.
  Future<http.Response> _sendRaw(Future<http.Response> Function() request) async {
    http.Response response;
    try {
      response = await request().timeout(ApiConfig.documentRequestTimeout);
    } on Exception catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException('Server returned ${response.statusCode}: ${_detailOf(response)}',
          statusCode: response.statusCode);
    }
    return response;
  }

  /// A structured refusal's `detail`, or null. [ApiException.detailType] is its `type` (`occurrence_is_fixed`,
  /// `mate_solve_did_not_converge`, ...; Origin O4: Mate to origin tells its refusals apart by it).
  static Map<String, dynamic>? _structuredDetailOf(http.Response response) {
    try {
      final decoded = jsonDecode(response.body);
      final detail = decoded is Map<String, dynamic> ? decoded['detail'] : null;
      return detail is Map<String, dynamic> ? detail : null;
    } on FormatException {
      return null;
    }
  }

  String _detailOf(http.Response response) {
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) {
        final detail = decoded['detail'];
        if (detail is String) return detail;
        // Every gear/rack-feature (and now `/gear/preview`) failure uses a
        // structured `{"type": ..., "detail": "..."}` shape (see the
        // backend's `app.document.gear._invalid_gear_parameters` and its
        // siblings) rather than a plain string - surface the inner
        // human-readable detail instead of the raw dict.
        if (detail is Map<String, dynamic> && detail['detail'] is String) {
          return detail['detail'] as String;
        }
        // F9(b): `{"type": "occurrence_not_found", "occurrence_id": "asm-1/c1"}` reads "occurrence not found: asm-1/c1", not the raw JSON.
        // Only `occurrence_not_found`: other structured types (`occurrence_is_fixed`, ...) are matched by their raw text elsewhere
        // (`ai_plan_translator.dart`), so their message stays the JSON.
        if (detail is Map<String, dynamic> && detail['type'] == 'occurrence_not_found') {
          final words = (detail['type'] as String).replaceAll('_', ' ');
          final extra = detail.entries.where((e) => e.key != 'type' && e.value is String && (e.value as String).isNotEmpty).firstOrNull;
          return extra == null ? words : '$words: ${extra.value}';
        }
      }
    } catch (_) {
      // Not JSON (or no `detail` field) - fall through to the raw body.
    }
    return response.body;
  }

  /// Bug fix (on-device feedback): starts a fresh, empty Document for the
  /// current session (full replace - see the backend's
  /// `start_new_document`'s own doc comment) - must be called before the
  /// first [createPart] of a "New Part"/cold-launch flow (see
  /// `PartScreen._loadPart`), otherwise that Part just piles onto whatever
  /// Document the session already has, rather than starting a genuinely
  /// independent one.
  Future<void> startNewDocument() => _send(
        () => _httpClient.post(_uri('/document/new'), headers: _headers),
        (_) {},
      );

  Future<PartDto> createPart(String name) => _send(
        () => _httpClient.post(
              _uri('/document/parts'),
              headers: _headers,
              body: jsonEncode({'name': name}),
            ),
        (body) => PartDto.fromJson(body as Map<String, dynamic>),
      );

  Future<PartDto> getPart(String partId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId'), headers: _headers),
        (body) => PartDto.fromJson(body as Map<String, dynamic>),
      );

  /// Part Properties: partial update of the free-text metadata fields only
  /// (material assignment has its own dedicated endpoints below) - omitted
  /// fields keep their current value, same convention every Feature Update
  /// call already uses.
  ///
  /// Save/project overhaul Phase 2 (`docs/save-project-overhaul-scope.md`
  /// §3.2): widened to also accept [name] - the assembly tree's own Rename
  /// action, when the renamed Occurrence's own Part is only instanced once
  /// in the current session. Unlike the metadata fields above, an empty/
  /// whitespace-only [name] is rejected by the backend with a 422 rather
  /// than silently applied - see `PartUpdate.name`'s own docstring.
  Future<PartDto> updatePart(
    String partId, {
    String? partNumber,
    String? description,
    String? revision,
    String? remarks,
    String? supplier,
    String? supplierPartNumber,
    String? name,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId'),
              headers: _headers,
              body: jsonEncode({
                if (partNumber != null) 'part_number': partNumber,
                if (description != null) 'description': description,
                if (revision != null) 'revision': revision,
                if (remarks != null) 'remarks': remarks,
                if (supplier != null) 'supplier': supplier,
                if (supplierPartNumber != null) 'supplier_part_number': supplierPartNumber,
                if (name != null) 'name': name,
              }),
            ),
        (body) => PartDto.fromJson(body as Map<String, dynamic>),
      );

  /// Hides ([hidden] true) or shows every target named: explicit [featureIds], whole [categories] (`plane`, `sketch`,
  /// `curve`, `body`, `surface`, resolved on the server from each Feature's `produces` when the call is made) and
  /// Origin items ([originItemIds], any of [kOriginItemIds]; Origin O3a). At least one target is needed. Returns
  /// the Part's whole state.
  ///
  /// [bodyIds] (a server that lists `visibility.bodies`) are single Bodies of a Feature that made several; with them go the Features left
  /// out of the mesh on screen ([rollbackExcludedFeatureIds]), since which Bodies there are can depend on it.
  Future<PartVisibilityDto> setVisibility(
    String partId, {
    required bool hidden,
    List<String> featureIds = const [],
    List<String> bodyIds = const [],
    List<String> rollbackExcludedFeatureIds = const [],
    List<String> categories = const [],
    List<String> originItemIds = const [],
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/visibility'),
              headers: _headers,
              body: jsonEncode({
                'hidden': hidden,
                'feature_ids': featureIds,
                'categories': categories,
                if (bodyIds.isNotEmpty) 'body_ids': bodyIds,
                if (bodyIds.isNotEmpty && rollbackExcludedFeatureIds.isNotEmpty)
                  'rollback_excluded_feature_ids': rollbackExcludedFeatureIds,
                if (originItemIds.isNotEmpty) 'origin_item_ids': originItemIds,
              }),
            ),
        (body) => PartVisibilityDto.fromJson(body as Map<String, dynamic>),
      );

  /// Sets (or, with `material: null`, clears) this Part's own default
  /// material.
  Future<PartDto> setDefaultMaterial(String partId, MaterialAssignmentDto? material) => _send(
        () => _httpClient.put(
              _uri('/document/parts/$partId/default-material'),
              headers: _headers,
              body: jsonEncode({'material': material?.toJson()}),
            ),
        (body) => PartDto.fromJson(body as Map<String, dynamic>),
      );

  /// Sets (or, with `material: null`, clears - reverting to the Part's own
  /// default) `bodyId`'s own material override.
  Future<PartDto> setBodyMaterial(String partId, String bodyId, MaterialAssignmentDto? material) => _send(
        () => _httpClient.put(
              _uri('/document/parts/$partId/bodies/$bodyId/material'),
              headers: _headers,
              body: jsonEncode({'material': material?.toJson()}),
            ),
        (body) => PartDto.fromJson(body as Map<String, dynamic>),
      );

  /// Part Properties' Mass field: volume/mass for every current Body -
  /// explicit/on-demand (a full geometry recompute), never implied by a
  /// plain [getPart].
  Future<MassPropertiesDto> getMassProperties(String partId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId/mass-properties'), headers: _headers),
        (body) => MassPropertiesDto.fromJson(body as Map<String, dynamic>),
      );

  Future<List<FeatureDto>> listFeatures(String partId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId/features'), headers: _headers),
        (body) => (body as List).map((f) => FeatureDto.fromJson(f as Map<String, dynamic>)).toList(),
      );

  Future<FeatureDto> getFeature(String partId, String featureId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId/features/$featureId'), headers: _headers),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// C3: exactly one of [plane] or [planeFeatureId] should be supplied - a
  /// fixed reference plane, or an existing CreatePlaneFeature's id to anchor
  /// this Sketch to instead (see the backend's
  /// `_validate_sketch_feature_payload`, which enforces the combination and
  /// that [planeFeatureId] resolves to a real, currently-resolvable Plane).
  /// [plane] defaults to `'XY'` for every pre-C3 call site that never passes
  /// [planeFeatureId] - passing both, or neither, is rejected server-side.
  ///
  /// [origin] (sketch origin, Item 3 of `docs/view-override-edit-alone-sketch-origin-plan.md`): omitted = the plane's own origin (what every caller got before, and
  /// what DIDSA-VR and the AI plan still get); [SketchOriginDto.auto] = the default for the anchor, stored now (a Body face's bottom-left corner as the Sketch is
  /// oriented, a disc face's centre; the plane's origin for a fixed plane); or a [SketchOriginDto].
  Future<FeatureDto> createSketchFeature(String partId, {String? plane = 'XY', String? planeFeatureId, Object? origin}) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/features/sketch'),
              headers: _headers,
              body: jsonEncode({
                if (planeFeatureId != null) 'plane_feature_id': planeFeatureId else 'plane': plane,
                if (origin != null) 'origin': _sketchOriginBody(origin),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  static Object _sketchOriginBody(Object origin) => origin is SketchOriginDto ? origin.toJson() : origin;

  /// Sets where an existing Sketch's local (0, 0) sits (`PATCH .../features/{featureId}/sketch-origin`): a [SketchOriginDto], [SketchOriginDto.auto] (the default for
  /// its anchor, worked out now against its CURRENT orientation) or `null` (the plane's own origin). Existing geometry keeps its local coordinates, so it moves with
  /// the origin, as flip and rotate do. 422 `origin_reference_not_upstream` for a Sketch Point of this Sketch or of a later one. Returns the Sketch's Feature row, whose
  /// [FeatureDto.resolvedSketchOrigin] says where it landed.
  Future<FeatureDto> updateSketchOrigin(String partId, String featureId, Object? origin) => _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/features/$featureId/sketch-origin'),
              headers: _headers,
              body: jsonEncode({'origin': origin == null ? null : _sketchOriginBody(origin)}),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Aligns an existing Sketch's +X axis to a straight Body edge or a Sketch Line of an EARLIER Sketch (`PATCH .../features/{featureId}/sketch-alignment`), or `null` to
  /// go back to the plane's own axes. A live reference. 422 `alignment_edge_not_straight` (a curve), `alignment_reference_not_upstream` (a Line of this Sketch or a
  /// later one), `alignment_edge_parallel_to_normal`. Returns the Sketch's Feature row with its new resolved frame; existing geometry keeps its local coordinates.
  Future<FeatureDto> updateSketchAlignment(String partId, String featureId, PathRefDto? ref) => _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/features/$featureId/sketch-alignment'),
              headers: _headers,
              body: jsonEncode({'x_axis_ref': ref?.toJson()}),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Prompt A4: [targetBodyIds] names which existing Body/Bodies (by id)
  /// this Extrude combines with - see A1's `ExtrudeFeatureCreate.target_body_ids`
  /// docstring (Boss: empty starts a brand-new Body; Cut: must be non-empty).
  ///
  /// Prompt G: [profileRefs] names which outer profile(s) of the Sketch to
  /// use - empty (the default) means every outer profile currently
  /// detected, matching the backend's own `ExtrudeFeatureCreate.
  /// profile_refs` default.
  Future<FeatureDto> createExtrudeFeature(
    String partId, {
    required String sketchFeatureId,
    required String extrudeType,
    required double startDistance,
    required double endDistance,
    List<String> targetBodyIds = const [],
    List<SketchEntityRefDto> profileRefs = const [],
    double? thickness,
    String? thicknessDirection,
    double? draftAngle,
    bool? draftOutward,
    AxisRefDto? directionRef,
    String? endType,
    String? endSide,
    PlaneRefDto? endRef,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/extrude-features'),
              headers: _headers,
              body: jsonEncode({
                'sketch_feature_id': sketchFeatureId,
                'extrude_type': extrudeType,
                'start_distance': startDistance,
                'end_distance': endDistance,
                'target_body_ids': targetBodyIds,
                'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
                if (thickness != null) 'thickness': thickness,
                if (thicknessDirection != null) 'thickness_direction': thicknessDirection,
                if (draftAngle != null) 'draft_angle': draftAngle,
                if (draftOutward != null) 'draft_outward': draftOutward,
                if (directionRef != null) 'direction_ref': directionRef.toJson(),
                if (endType != null) 'end_type': endType,
                if (endSide != null) 'end_side': endSide,
                if (endRef != null) 'end_ref': endRef.toJson(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing ExtrudeFeature - any subset of
  /// [extrudeType]/[startDistance]/[endDistance]/[targetBodyIds]/
  /// [profileRefs]/[thicknessDirection] may be supplied, mirroring the
  /// backend's `ExtrudeFeatureUpdate` (omitted fields keep their current
  /// value - [targetBodyIds]/[profileRefs] null omits it, matching the
  /// others, so a live-preview re-solve that never touched target-body/
  /// profile picking doesn't accidentally clear it). Used for the
  /// live-preview debounced re-solve.
  ///
  /// Feature 5: [clearThickness]/[clearDraftAngle] send an explicit JSON
  /// `null` for `thickness`/`draft_angle` when the matching value is null -
  /// the backend treats an explicit null as "turn thin-wall/draft off"
  /// (omitted still means "keep"), needed since the two are mutually
  /// exclusive and switching from one to the other must clear the old one
  /// in the same PATCH. [clearDirectionRef]/[clearEndRef] do the same for
  /// `direction_ref`/`end_ref`. [restore]: these are the values it had before (Cancel), so the
  /// server saves them also when they no longer build. Only for one that lists `extrude.restore`.
  Future<FeatureDto> updateExtrudeFeature(
    String partId,
    String featureId, {
    String? extrudeType,
    double? startDistance,
    double? endDistance,
    List<String>? targetBodyIds,
    List<SketchEntityRefDto>? profileRefs,
    double? thickness,
    bool clearThickness = false,
    String? thicknessDirection,
    double? draftAngle,
    bool clearDraftAngle = false,
    bool? draftOutward,
    AxisRefDto? directionRef,
    bool clearDirectionRef = false,
    String? endType,
    String? endSide,
    PlaneRefDto? endRef,
    bool clearEndRef = false,
    bool restore = false,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/extrude-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (extrudeType != null) 'extrude_type': extrudeType,
                if (startDistance != null) 'start_distance': startDistance,
                if (endDistance != null) 'end_distance': endDistance,
                if (targetBodyIds != null) 'target_body_ids': targetBodyIds,
                if (profileRefs != null)
                  'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
                if (thickness != null || clearThickness) 'thickness': thickness,
                if (thicknessDirection != null) 'thickness_direction': thicknessDirection,
                if (draftAngle != null || clearDraftAngle) 'draft_angle': draftAngle,
                if (draftOutward != null) 'draft_outward': draftOutward,
                if (directionRef != null || clearDirectionRef) 'direction_ref': directionRef?.toJson(),
                if (endType != null) 'end_type': endType,
                if (endSide != null) 'end_side': endSide,
                if (endRef != null || clearEndRef) 'end_ref': endRef?.toJson(),
                if (restore) 'restore': true,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a SurfaceFeature - "Extrude but a shell instead of a solid"
  /// (see the backend `SurfaceFeature`'s own docstring): extrudes
  /// [sketchFeatureId]'s wire (open or closed) into a non-solid Surface, no
  /// [targetBodyIds] concept at all (unlike [createExtrudeFeature]). Same
  /// [startDistance]/[endDistance] signed-distance convention as Extrude.
  /// [directionRef] null (the default) extrudes normal to the backing
  /// Sketch's own host plane; [profileRefs] mirrors [createExtrudeFeature]'s
  /// own field exactly, and is only meaningful when the backing Sketch
  /// resolves to a closed (or MultiProfile) profile rather than a single
  /// open chain.
  Future<FeatureDto> createSurfaceFeature(
    String partId, {
    required String sketchFeatureId,
    required double startDistance,
    required double endDistance,
    AxisRefDto? directionRef,
    List<SketchEntityRefDto> profileRefs = const [],
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/surface-features'),
              headers: _headers,
              body: jsonEncode({
                'sketch_feature_id': sketchFeatureId,
                'start_distance': startDistance,
                'end_distance': endDistance,
                if (directionRef != null) 'direction_ref': directionRef.toJson(),
                'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing SurfaceFeature - any subset of
  /// [sketchFeatureId]/[startDistance]/[endDistance]/[directionRef]/
  /// [profileRefs] may be supplied, mirroring [updateExtrudeFeature]'s
  /// omitted-fields-keep-current-value convention. Used for the
  /// live-preview debounced re-solve.
  Future<FeatureDto> updateSurfaceFeature(
    String partId,
    String featureId, {
    String? sketchFeatureId,
    double? startDistance,
    double? endDistance,
    AxisRefDto? directionRef,
    List<SketchEntityRefDto>? profileRefs,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/surface-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (sketchFeatureId != null) 'sketch_feature_id': sketchFeatureId,
                if (startDistance != null) 'start_distance': startDistance,
                if (endDistance != null) 'end_distance': endDistance,
                if (directionRef != null) 'direction_ref': directionRef.toJson(),
                if (profileRefs != null)
                  'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Prompt D: creates a FilletFeature - rounds every edge in [edgeRefs]
  /// (all must belong to the same Body) with one shared [radius]. The
  /// backend validates payload shape and resolvability before persisting
  /// (`mixed_body_selection`/`fillet_failed`/`missing_reference` on
  /// failure - see `app.document.router.create_fillet_feature`), this
  /// method just serializes whatever it's given.
  Future<FeatureDto> createFilletFeature(
    String partId, {
    required List<SubShapeRefDto> edgeRefs,
    required double radius,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/fillet-features'),
              headers: _headers,
              body: jsonEncode({
                'edge_refs': edgeRefs.map((r) => r.toJson()).toList(),
                'radius': radius,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Measure tool: a stateless, read-only geometry query over 1-2
  /// already-picked entities - POST /parts/{id}/measure. Unlike every
  /// create*Feature call in this file, this never persists anything (no
  /// Feature is created) and has no matching update/delete counterpart -
  /// it's called fresh on every selection change (see
  /// `PartScreen._scheduleMeasureQuery`).
  /// Which Feature made each face (`POST /parts/{id}/face-owner-features`, bug report 2026-11-17 item 2A): what a face pick adds to a
  /// Pattern / Mirror scope on the Feature tab. One Feature id per face, in order. [rollbackExcludedFeatureIds]: Features rolled back
  /// in this session, which made nothing.
  Future<List<String>> faceOwnerFeatures(
    String partId,
    List<MeasureEntityRefDto> faces, {
    List<String> rollbackExcludedFeatureIds = const [],
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/face-owner-features'),
              headers: _headers,
              body: jsonEncode({
                'faces': faces.map((f) => f.toJson()).toList(),
                if (rollbackExcludedFeatureIds.isNotEmpty) 'rollback_excluded_feature_ids': rollbackExcludedFeatureIds,
              }),
            ),
        (body) => [
          for (final entry in ((body as Map<String, dynamic>)['features'] as List)) (entry as Map<String, dynamic>)['feature_id'] as String,
        ],
      );

  Future<MeasurementResultDto> measure(String partId, List<MeasureEntityRefDto> refs) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/measure'),
              headers: _headers,
              body: jsonEncode({'refs': refs.map((r) => r.toJson()).toList()}),
            ),
        (body) => MeasurementResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// Bug fix (assembly testing: "pattern component tool: selecting a
  /// custom line to use as a direction always seems to silently fail and
  /// fall back to using an X/Y/Z direction vector") - POST
  /// /parts/{id}/component-pattern-direction. Resolves a picked edge (any
  /// placed Occurrence's own geometry, or the root Part's own body) into a
  /// plain unit direction vector, reusing the Measure tool's own single-
  /// entity axis resolution server-side - see
  /// `ComponentPatternDirectionFromRefRequest`'s own doc comment for why
  /// this resolves once, at pick time, rather than persisting a `direction_
  /// ref` on the pattern itself. Throws the same `missing_reference`
  /// [ApiException] `measure` does if [ref] no longer resolves, or a new
  /// `invalid_direction_ref` one if it resolves to something with no
  /// well-defined direction (a vertex, a face, a spline).
  Future<List<double>> componentPatternDirectionFromRef(String partId, MeasureEntityRefDto ref) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/component-pattern-direction'),
              headers: _headers,
              body: jsonEncode({'ref': ref.toJson()}),
            ),
        (body) => ((body as Map<String, dynamic>)['direction'] as List).map((v) => (v as num).toDouble()).toList(),
      );

  /// Partial update for an existing FilletFeature - either/both of
  /// [edgeRefs]/[radius] may be supplied; omitted fields keep their
  /// current value. Used for the live-preview debounced re-solve, same
  /// pattern as [updateExtrudeFeature].
  Future<FeatureDto> updateFilletFeature(
    String partId,
    String featureId, {
    List<SubShapeRefDto>? edgeRefs,
    double? radius,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/fillet-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (edgeRefs != null) 'edge_refs': edgeRefs.map((r) => r.toJson()).toList(),
                if (radius != null) 'radius': radius,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Prompt E: creates a ChamferFeature - mirrors [createFilletFeature]
  /// exactly, substituting [distance] for `radius` (`mixed_body_selection`/
  /// `chamfer_failed`/`missing_reference` on failure - see
  /// `app.document.router.create_chamfer_feature`).
  ///
  /// Feature 3: [edgeOptions] (index into [edgeRefs] -> per-edge angle/flip)
  /// is only sent when non-empty, so a plain symmetric chamfer's payload is
  /// unchanged.
  Future<FeatureDto> createChamferFeature(
    String partId, {
    required List<SubShapeRefDto> edgeRefs,
    required double distance,
    Map<int, ChamferEdgeOptionsDto> edgeOptions = const {},
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/chamfer-features'),
              headers: _headers,
              body: jsonEncode({
                'edge_refs': edgeRefs.map((r) => r.toJson()).toList(),
                'distance': distance,
                if (edgeOptions.isNotEmpty) 'edge_options': _chamferEdgeOptionsToJson(edgeOptions),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing ChamferFeature - mirrors
  /// [updateFilletFeature] exactly. Feature 3: [edgeOptions] follows the
  /// same omitted-keeps-current convention - null leaves the Feature's
  /// existing per-edge options alone, an empty map clears them.
  Future<FeatureDto> updateChamferFeature(
    String partId,
    String featureId, {
    List<SubShapeRefDto>? edgeRefs,
    double? distance,
    Map<int, ChamferEdgeOptionsDto>? edgeOptions,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/chamfer-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (edgeRefs != null) 'edge_refs': edgeRefs.map((r) => r.toJson()).toList(),
                if (distance != null) 'distance': distance,
                if (edgeOptions != null) 'edge_options': _chamferEdgeOptionsToJson(edgeOptions),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Pattern/Mirror scoping's Phase 1: creates a MirrorFeature reflecting
  /// [sourceBodyIds]' single Body (Phase 1 scope - see the backend's
  /// `_validate_mirror_source_body_ids`) across [mirrorPlane]. The backend
  /// validates payload shape and resolvability before persisting
  /// (`missing_reference`/`non_planar_reference`/`mirror_failed` on
  /// failure - see `app.document.router.create_mirror_feature`), this
  /// method just serializes whatever it's given, mirroring
  /// [createChamferFeature]'s own shape.
  Future<FeatureDto> createMirrorFeature(
    String partId, {
    required List<String> sourceBodyIds,
    required PlaneRefDto mirrorPlane,
    List<String> sourceFeatureIds = const [],
    MergeMode merge = MergeMode.keepSeparate,
    // Pattern/Mirror scoping's Phase 8 (`docs/pattern-mirror-scope.md`
    // §2.11/§4): a third, mutually-exclusive seed-picking mode - see
    // `FeatureDto.toolFeatureId`'s own doc comment.
    String? toolFeatureId,
    // Several tool Features mirrored together (sent as `tool_feature_ids`; the backend reports the first as `tool_feature_id`). Wins over [toolFeatureId].
    List<String>? toolFeatureIds,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/mirror-features'),
              headers: _headers,
              body: jsonEncode({
                'source_body_ids': sourceBodyIds,
                'mirror_plane': mirrorPlane.toJson(),
                'source_feature_ids': sourceFeatureIds,
                'merge': merge.apiValue,
                if (toolFeatureIds != null && toolFeatureIds.isNotEmpty)
                  'tool_feature_ids': toolFeatureIds
                else if (toolFeatureId != null)
                  'tool_feature_id': toolFeatureId,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing MirrorFeature - any of [sourceBodyIds]/
  /// [mirrorPlane]/[sourceFeatureIds]/[merge]/[toolFeatureId] may be
  /// supplied; omitted fields keep their current value. Used for the
  /// live-preview debounced re-solve, same pattern as [updateFilletFeature].
  Future<FeatureDto> updateMirrorFeature(
    String partId,
    String featureId, {
    List<String>? sourceBodyIds,
    PlaneRefDto? mirrorPlane,
    List<String>? sourceFeatureIds,
    MergeMode? merge,
    String? toolFeatureId,
    // Several tool Features mirrored together (sent as `tool_feature_ids`). Wins over [toolFeatureId].
    List<String>? toolFeatureIds,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/mirror-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (sourceBodyIds != null) 'source_body_ids': sourceBodyIds,
                if (mirrorPlane != null) 'mirror_plane': mirrorPlane.toJson(),
                if (sourceFeatureIds != null) 'source_feature_ids': sourceFeatureIds,
                if (merge != null) 'merge': merge.apiValue,
                if (toolFeatureIds != null && toolFeatureIds.isNotEmpty)
                  'tool_feature_ids': toolFeatureIds
                else if (toolFeatureId != null)
                  'tool_feature_id': toolFeatureId,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Boolean family, first entry: creates a MergeFeature fusing every Body
  /// named in [bodyIds] (2+ required - see the backend's
  /// `_validate_merge_body_ids`) into a single Body. Symmetric, no target/
  /// tool distinction, no options - mirrors [createMirrorFeature]'s own
  /// shape, minus every Mirror-specific field this Feature has no concept
  /// of at all.
  Future<FeatureDto> createMergeFeature(
    String partId, {
    required List<String> bodyIds,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/merge-features'),
              headers: _headers,
              body: jsonEncode({'body_ids': bodyIds}),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing MergeFeature - [bodyIds] may be
  /// supplied; omitted keeps its current value. Used for the live-preview
  /// debounced re-solve, same pattern as [updateFilletFeature].
  Future<FeatureDto> updateMergeFeature(
    String partId,
    String featureId, {
    List<String>? bodyIds,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/merge-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (bodyIds != null) 'body_ids': bodyIds,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Direct Editing family (first entry): creates a DeleteBodyFeature
  /// removing every Body named in [bodyIds] (1+ required - see the
  /// backend's `_validate_delete_body_ids`) entirely. Mirrors
  /// [createMergeFeature]'s own shape exactly, just a lower floor (deleting
  /// a single Body is the common case, unlike merging one).
  Future<FeatureDto> createDeleteBodyFeature(
    String partId, {
    required List<String> bodyIds,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/delete-body-features'),
              headers: _headers,
              body: jsonEncode({'body_ids': bodyIds}),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing DeleteBodyFeature - mirrors
  /// [updateMergeFeature]'s own shape exactly.
  Future<FeatureDto> updateDeleteBodyFeature(
    String partId,
    String featureId, {
    List<String>? bodyIds,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/delete-body-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (bodyIds != null) 'body_ids': bodyIds,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Direct Editing family (second entry): creates a ScaleBodyFeature
  /// uniformly scaling [bodyId] by [factor] (> 0 required - see the
  /// backend's `_validate_scale_body_factor`) about its own current
  /// bounding-box centre. Mirrors [createFilletFeature]'s shape, a single
  /// numeric field just like `radius`.
  Future<FeatureDto> createScaleBodyFeature(
    String partId, {
    required String bodyId,
    required double factor,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/scale-body-features'),
              headers: _headers,
              body: jsonEncode({'body_id': bodyId, 'factor': factor}),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing ScaleBodyFeature - mirrors
  /// [updateFilletFeature]'s own shape exactly.
  Future<FeatureDto> updateScaleBodyFeature(
    String partId,
    String featureId, {
    String? bodyId,
    double? factor,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/scale-body-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (bodyId != null) 'body_id': bodyId,
                if (factor != null) 'factor': factor,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Direct Editing family (third entry, "Move/Copy Body"): creates a
  /// MoveBodyFeature translating [bodyId] by [delta] (a `[dx, dy, dz]`
  /// triple) and/or rotating it [rotationAngleDegrees] around
  /// [rotationAxis] (null - the default - means no rotation, translate-only
  /// being the common case). [copy] (default `false`) mirrors
  /// [consumeToolBodies]'s plain-bool convention.
  Future<FeatureDto> createMoveBodyFeature(
    String partId, {
    required String bodyId,
    required List<double> delta,
    AxisRefDto? rotationAxis,
    double rotationAngleDegrees = 0.0,
    bool copy = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/move-body-features'),
              headers: _headers,
              // Wire key is `make_copy` - see `FeatureDto.moveBodyCopy`'s own
              // doc comment for why (a pydantic.BaseModel.copy() collision
              // on the backend's own schema).
              body: jsonEncode({
                'body_id': bodyId,
                'delta': delta,
                if (rotationAxis != null) 'rotation_axis': rotationAxis.toJson(),
                'rotation_angle_degrees': rotationAngleDegrees,
                'make_copy': copy,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing MoveBodyFeature - mirrors
  /// [updateScaleBodyFeature]'s own shape exactly. Omitting a field (null)
  /// keeps its current value, per the backend's own "omitted keeps current"
  /// convention. The turn is the exception (O7, `docs/origin-scope.md`
  /// section 14): [clearRotationAxis] sends an explicit `"rotation_axis": null`,
  /// which the backend now reads as "remove the axis" (an older backend read
  /// every null as "keep", so against one it changes nothing, as before).
  /// A turn is removed with an angle too: `rotation_angle_degrees` 0.0 is
  /// what [rotationAngleDegrees] sends, and an axis-less feature does not turn.
  Future<FeatureDto> updateMoveBodyFeature(
    String partId,
    String featureId, {
    String? bodyId,
    List<double>? delta,
    AxisRefDto? rotationAxis,
    bool clearRotationAxis = false,
    double? rotationAngleDegrees,
    bool? copy,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/move-body-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (bodyId != null) 'body_id': bodyId,
                if (delta != null) 'delta': delta,
                if (rotationAxis != null) 'rotation_axis': rotationAxis.toJson(),
                if (rotationAxis == null && clearRotationAxis) 'rotation_axis': null,
                if (rotationAngleDegrees != null) 'rotation_angle_degrees': rotationAngleDegrees,
                if (copy != null) 'make_copy': copy,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Direct Editing family (fourth entry), V2: creates a DeleteFaceFeature
  /// removing every face in [faceRefs] (1+, all sharing one Body) and
  /// healing the opening(s) closed - see the backend's `app.document.
  /// delete_face` for the fail-closed contract (`delete_face_failed`/
  /// `mixed_body_selection`/`unsupported_surface_type`/`missing_reference`
  /// on failure).
  Future<FeatureDto> createDeleteFaceFeature(
    String partId, {
    required List<SubShapeRefDto> faceRefs,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/delete-face-features'),
              headers: _headers,
              body: jsonEncode({'face_refs': faceRefs.map((r) => r.toJson()).toList()}),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing DeleteFaceFeature - mirrors
  /// [updateFilletFeature]'s own shape exactly.
  Future<FeatureDto> updateDeleteFaceFeature(
    String partId,
    String featureId, {
    List<SubShapeRefDto>? faceRefs,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/delete-face-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (faceRefs != null) 'face_refs': faceRefs.map((r) => r.toJson()).toList(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Shell: creates a ShellFeature hollowing [bodyId], opening every face in
  /// [facesToRemove] (1+, all on [bodyId]) and giving every remaining face
  /// a uniform wall [thickness] (> 0) grown on the side named by
  /// [thicknessDirection] (`'outward'`/`'inward'`/`'symmetric'`) - see the
  /// backend's `app.document.router.create_shell_feature`
  /// (`shell_failed`/`mixed_body_selection`/`missing_reference` on failure).
  Future<FeatureDto> createShellFeature(
    String partId, {
    required String bodyId,
    required List<SubShapeRefDto> facesToRemove,
    required double thickness,
    String thicknessDirection = 'outward',
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/shell-features'),
              headers: _headers,
              body: jsonEncode({
                'body_id': bodyId,
                'faces_to_remove': facesToRemove.map((r) => r.toJson()).toList(),
                'thickness': thickness,
                'thickness_direction': thicknessDirection,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing ShellFeature - mirrors
  /// [updateChamferFeature]'s omitted-keeps-current-value shape.
  Future<FeatureDto> updateShellFeature(
    String partId,
    String featureId, {
    String? bodyId,
    List<SubShapeRefDto>? facesToRemove,
    double? thickness,
    String? thicknessDirection,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/shell-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (bodyId != null) 'body_id': bodyId,
                if (facesToRemove != null)
                  'faces_to_remove': facesToRemove.map((r) => r.toJson()).toList(),
                if (thickness != null) 'thickness': thickness,
                if (thicknessDirection != null) 'thickness_direction': thicknessDirection,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Direct Editing family (fifth/last entry), V2: creates a MoveFaceFeature
  /// moving every face in [faceRefs] via exactly one of [offsetDistance]
  /// (along each face's own outward normal, via `BRepOffset_MakeOffset` -
  /// the only mode [faceRefs] may hold more than one entry for), [delta]
  /// (an explicit `[dx, dy, dz]` world-space translation), or
  /// [directionRef]+[directionDistance] (along a picked edge's direction,
  /// [directionDistance]'s sign acting as "Flip direction" - mirrors
  /// Extrude's flip-via-sign convention) - the latter two require exactly
  /// one entry in [faceRefs] (v1's unchanged single-planar-face technique).
  /// Callers supply exactly one of the three mode fields - matches the
  /// backend's own `MoveFaceFeatureCreate` "exactly one of three modes"
  /// contract (`app.document.router._validate_move_face_payload`), not
  /// enforced here. See the backend's `app.document.move_face` for the
  /// fail-closed contract (`move_face_failed`/`move_face_null_result`/
  /// `unsupported_surface_type`/`mixed_body_selection`/`missing_reference`
  /// on failure).
  Future<FeatureDto> createMoveFaceFeature(
    String partId, {
    required List<SubShapeRefDto> faceRefs,
    double? offsetDistance,
    List<double>? delta,
    AxisRefDto? directionRef,
    double? directionDistance,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/move-face-features'),
              headers: _headers,
              body: jsonEncode({
                'face_refs': faceRefs.map((r) => r.toJson()).toList(),
                if (offsetDistance != null) 'offset_distance': offsetDistance,
                if (delta != null) 'delta': delta,
                if (directionRef != null) 'direction_ref': directionRef.toJson(),
                if (directionDistance != null) 'direction_distance': directionDistance,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing MoveFaceFeature - mirrors
  /// [updateScaleBodyFeature]'s own shape for [faceRefs] (omitted keeps its
  /// current value), but **always** sends all four of [offsetDistance]/
  /// [delta]/[directionRef]/[directionDistance] (as an explicit JSON `null`
  /// for whichever three don't apply), never omits them. This is
  /// deliberate, not an oversight: `MoveFaceFeatureUpdate`'s own backend
  /// docstring warns that switching modes via PATCH requires the new
  /// mode's field(s) *and* an explicit null for every other mode's own
  /// field(s) in the same request - the router does not clear a field just
  /// because a different mode's field was supplied. Safe to always resend
  /// full mode state this way since every caller in this client already
  /// tracks its one current mode and re-sends it in full on every
  /// debounced tick regardless.
  Future<FeatureDto> updateMoveFaceFeature(
    String partId,
    String featureId, {
    List<SubShapeRefDto>? faceRefs,
    double? offsetDistance,
    List<double>? delta,
    AxisRefDto? directionRef,
    double? directionDistance,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/move-face-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (faceRefs != null)
                  'face_refs': faceRefs.map((r) => r.toJson()).toList(),
                'offset_distance': offsetDistance,
                'delta': delta,
                'direction_ref': directionRef?.toJson(),
                'direction_distance': directionDistance,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Boolean family, Subtract/Common: creates a BooleanFeature folding every
  /// Body named in [toolBodyIds] (1+ required) into/against every Body
  /// named in [targetBodyIds] (1+ required, disjoint from [toolBodyIds] -
  /// see the backend's `_validate_boolean_body_ids`) via [operation].
  /// [consumeToolBodies] (default `true`, matching the backend's own
  /// `BooleanFeature.consume_tool_bodies` default) mirrors
  /// [createMergeFeature]'s own shape, minus every Merge-specific symmetric-
  /// fuse assumption this Feature doesn't share.
  Future<FeatureDto> createBooleanFeature(
    String partId, {
    required BooleanOperation operation,
    required List<String> targetBodyIds,
    required List<String> toolBodyIds,
    bool consumeToolBodies = true,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/boolean-features'),
              headers: _headers,
              body: jsonEncode({
                'operation': operation.apiValue,
                'target_body_ids': targetBodyIds,
                'tool_body_ids': toolBodyIds,
                'consume_tool_bodies': consumeToolBodies,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing BooleanFeature - any of [operation]/
  /// [targetBodyIds]/[toolBodyIds]/[consumeToolBodies] may be supplied;
  /// omitted fields keep their current value. Used for the live-preview
  /// debounced re-solve, same pattern as [updateMergeFeature].
  Future<FeatureDto> updateBooleanFeature(
    String partId,
    String featureId, {
    BooleanOperation? operation,
    List<String>? targetBodyIds,
    List<String>? toolBodyIds,
    bool? consumeToolBodies,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/boolean-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (operation != null) 'operation': operation.apiValue,
                if (targetBodyIds != null) 'target_body_ids': targetBodyIds,
                if (toolBodyIds != null) 'tool_body_ids': toolBodyIds,
                if (consumeToolBodies != null) 'consume_tool_bodies': consumeToolBodies,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Boolean family, fourth/last entry: creates a `SplitFeature` dividing
  /// [targetBodyId] into two independent, surviving pieces along `tool` -
  /// exactly one of [toolPlaneRef]/[toolSurfaceFeatureId]/
  /// [toolSketchLineRef] must be supplied (the backend's own `_validate_
  /// split_tool_ref` enforces this; not checked client-side, mirroring
  /// every other "exactly one of N" wire shape in this file, e.g.
  /// [PlaneRefDto] itself). Mirrors [createBooleanFeature]'s own
  /// target/tool shape, minus `consumeToolBodies` - Split has no such
  /// concept, the tool is never a registered Body of its own the way a
  /// Boolean's `tool_body_ids` is.
  Future<FeatureDto> createSplitFeature(
    String partId, {
    required String targetBodyId,
    PlaneRefDto? toolPlaneRef,
    String? toolSurfaceFeatureId,
    SketchEntityRefDto? toolSketchLineRef,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/split-features'),
              headers: _headers,
              body: jsonEncode({
                'target_body_id': targetBodyId,
                'tool': {
                  if (toolPlaneRef != null) 'plane_ref': toolPlaneRef.toJson(),
                  if (toolSurfaceFeatureId != null) 'surface_feature_id': toolSurfaceFeatureId,
                  if (toolSketchLineRef != null) 'sketch_line_ref': toolSketchLineRef.toJson(),
                },
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing SplitFeature - [targetBodyId] may be
  /// supplied on its own; a `tool` change replaces the whole `tool` object
  /// at once (supplying any of [toolPlaneRef]/[toolSurfaceFeatureId]/
  /// [toolSketchLineRef] sends the entire new `tool`, matching the
  /// backend's own `SplitToolRef` being an indivisible "exactly one of
  /// three" value, not independently patchable fields) - omitted fields
  /// otherwise keep their current value.
  Future<FeatureDto> updateSplitFeature(
    String partId,
    String featureId, {
    String? targetBodyId,
    PlaneRefDto? toolPlaneRef,
    String? toolSurfaceFeatureId,
    SketchEntityRefDto? toolSketchLineRef,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/split-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (targetBodyId != null) 'target_body_id': targetBodyId,
                if (toolPlaneRef != null || toolSurfaceFeatureId != null || toolSketchLineRef != null)
                  'tool': {
                    if (toolPlaneRef != null) 'plane_ref': toolPlaneRef.toJson(),
                    if (toolSurfaceFeatureId != null) 'surface_feature_id': toolSurfaceFeatureId,
                    if (toolSketchLineRef != null) 'sketch_line_ref': toolSketchLineRef.toJson(),
                  },
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Pattern/Mirror scoping's Phase 2/4: creates a PatternFeature repeating
  /// [sourceBodyIds]' single Body (exactly one entry - unlike Mirror,
  /// Pattern's own multi-body seeding remains Phase 6 scope, see the
  /// backend's `_validate_pattern_source_body_ids`), either Rectangular
  /// (`patternType='rectangular'`, the default) - along [direction1]
  /// ([count1] instances, [spacing1] apart), optionally crossed with
  /// [direction2] for a 2D grid - or Circular (`patternType='circular'`) -
  /// [countAngular] instances spread across [angleTotal] degrees around
  /// [axis]. The backend validates payload shape and resolvability before
  /// persisting (`missing_reference`/`non_linear_edge`/`unsupported_axis_edge`/
  /// `non_cylindrical_face`/`invalid_direction_ref`/`invalid_axis_ref`/
  /// `pattern_failed` on failure - see `app.document.router.
  /// create_pattern_feature`), this method just serializes whatever it's
  /// given, mirroring [createMirrorFeature]'s own shape.
  Future<FeatureDto> createPatternFeature(
    String partId, {
    required List<String> sourceBodyIds,
    List<String> sourceFeatureIds = const [],
    String patternType = 'rectangular',
    AxisRefDto? direction1,
    int count1 = 1,
    double spacing1 = 0.0,
    bool reverse1 = false,
    AxisRefDto? direction2,
    int count2 = 1,
    double spacing2 = 0.0,
    bool reverse2 = false,
    AxisRefDto? axis,
    int countAngular = 1,
    double angleTotal = 360.0,
    bool reverseAngular = false,
    PatternOrientationMode orientationMode = PatternOrientationMode.rotateWithPattern,
    List<int> skipIndices = const [],
    MergeMode merge = MergeMode.keepSeparate,
    // Pattern/Mirror scoping's Phase 8: mirrors [createMirrorFeature]'s own
    // identical addition.
    String? toolFeatureId,
    // Several tool Features patterned together (sent as `tool_feature_ids`; the backend reports the first as `tool_feature_id`). Wins over [toolFeatureId].
    List<String>? toolFeatureIds,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/pattern-features'),
              headers: _headers,
              body: jsonEncode({
                'source_body_ids': sourceBodyIds,
                'source_feature_ids': sourceFeatureIds,
                'pattern_type': patternType,
                if (direction1 != null) 'direction_1': direction1.toJson(),
                'count_1': count1,
                'spacing_1': spacing1,
                'reverse_1': reverse1,
                if (direction2 != null) 'direction_2': direction2.toJson(),
                'count_2': count2,
                'spacing_2': spacing2,
                'reverse_2': reverse2,
                if (axis != null) 'axis': axis.toJson(),
                'count_angular': countAngular,
                'angle_total': angleTotal,
                'reverse_angular': reverseAngular,
                'orientation_mode': orientationMode.apiValue,
                'skip_indices': skipIndices,
                'merge': merge.apiValue,
                if (toolFeatureIds != null && toolFeatureIds.isNotEmpty)
                  'tool_feature_ids': toolFeatureIds
                else if (toolFeatureId != null)
                  'tool_feature_id': toolFeatureId,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// `docs/lod-strategy/01-design.md` SS4/SS8 chunk 5: the 3D coarse
  /// analogue of [createPatternFeature], for a not-yet-created payload -
  /// every instance realized via the same rigid-transform placement the
  /// real construction uses, but never fused, instead of the full fuse-
  /// chain construction `merge=fuseIntoOne`/[toolFeatureId] would otherwise
  /// require. Same params as [createPatternFeature] (mirrors it exactly),
  /// but nothing is persisted - the returned Bodies are tagged
  /// `source: 'coarse'` and use synthetic, session-local ids, never a real
  /// Feature's own body id.
  Future<List<BodyMeshDto>> previewPatternFeatureCoarse(
    String partId, {
    required List<String> sourceBodyIds,
    List<String> sourceFeatureIds = const [],
    String patternType = 'rectangular',
    AxisRefDto? direction1,
    int count1 = 1,
    double spacing1 = 0.0,
    bool reverse1 = false,
    AxisRefDto? direction2,
    int count2 = 1,
    double spacing2 = 0.0,
    bool reverse2 = false,
    AxisRefDto? axis,
    int countAngular = 1,
    double angleTotal = 360.0,
    bool reverseAngular = false,
    PatternOrientationMode orientationMode = PatternOrientationMode.rotateWithPattern,
    List<int> skipIndices = const [],
    MergeMode merge = MergeMode.keepSeparate,
    String? toolFeatureId,
    // Several tool Features patterned together (sent as `tool_feature_ids`; the backend reports the first as `tool_feature_id`). Wins over [toolFeatureId].
    List<String>? toolFeatureIds,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/pattern-features/coarse-preview'),
              headers: _headers,
              body: jsonEncode({
                'source_body_ids': sourceBodyIds,
                'source_feature_ids': sourceFeatureIds,
                'pattern_type': patternType,
                if (direction1 != null) 'direction_1': direction1.toJson(),
                'count_1': count1,
                'spacing_1': spacing1,
                'reverse_1': reverse1,
                if (direction2 != null) 'direction_2': direction2.toJson(),
                'count_2': count2,
                'spacing_2': spacing2,
                'reverse_2': reverse2,
                if (axis != null) 'axis': axis.toJson(),
                'count_angular': countAngular,
                'angle_total': angleTotal,
                'reverse_angular': reverseAngular,
                'orientation_mode': orientationMode.apiValue,
                'skip_indices': skipIndices,
                'merge': merge.apiValue,
                if (toolFeatureIds != null && toolFeatureIds.isNotEmpty)
                  'tool_feature_ids': toolFeatureIds
                else if (toolFeatureId != null)
                  'tool_feature_id': toolFeatureId,
              }),
            ),
        (body) =>
            (body as List).map((b) => BodyMeshDto.fromJson(b as Map<String, dynamic>)).toList(),
      );

  /// Partial update for an existing PatternFeature - any subset of fields
  /// may be supplied; omitted fields keep their current value. Used for the
  /// live-preview debounced re-solve, same pattern as [updateMirrorFeature].
  /// `patternType` is deliberately not a parameter here at all - the
  /// backend never revises it on update (see `PatternFeatureUpdate`'s own
  /// docstring), so there is nothing for this method to send.
  Future<FeatureDto> updatePatternFeature(
    String partId,
    String featureId, {
    List<String>? sourceBodyIds,
    List<String>? sourceFeatureIds,
    AxisRefDto? direction1,
    int? count1,
    double? spacing1,
    bool? reverse1,
    AxisRefDto? direction2,
    int? count2,
    double? spacing2,
    bool? reverse2,
    AxisRefDto? axis,
    int? countAngular,
    double? angleTotal,
    bool? reverseAngular,
    PatternOrientationMode? orientationMode,
    List<int>? skipIndices,
    MergeMode? merge,
    String? toolFeatureId,
    // Several tool Features patterned together (sent as `tool_feature_ids`; the backend reports the first as `tool_feature_id`). Wins over [toolFeatureId].
    List<String>? toolFeatureIds,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/pattern-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (sourceBodyIds != null) 'source_body_ids': sourceBodyIds,
                if (sourceFeatureIds != null) 'source_feature_ids': sourceFeatureIds,
                if (direction1 != null) 'direction_1': direction1.toJson(),
                if (count1 != null) 'count_1': count1,
                if (spacing1 != null) 'spacing_1': spacing1,
                if (reverse1 != null) 'reverse_1': reverse1,
                if (direction2 != null) 'direction_2': direction2.toJson(),
                if (count2 != null) 'count_2': count2,
                if (spacing2 != null) 'spacing_2': spacing2,
                if (reverse2 != null) 'reverse_2': reverse2,
                if (axis != null) 'axis': axis.toJson(),
                if (countAngular != null) 'count_angular': countAngular,
                if (angleTotal != null) 'angle_total': angleTotal,
                if (reverseAngular != null) 'reverse_angular': reverseAngular,
                if (orientationMode != null) 'orientation_mode': orientationMode.apiValue,
                // Phase 3: `null` (omitted) leaves the Feature's current
                // skip set untouched; `[]` explicitly un-skips every
                // previously-skipped instance - see the backend's
                // `PatternFeatureUpdate.skip_indices` own docstring.
                if (skipIndices != null) 'skip_indices': skipIndices,
                if (merge != null) 'merge': merge.apiValue,
                if (toolFeatureIds != null && toolFeatureIds.isNotEmpty)
                  'tool_feature_ids': toolFeatureIds
                else if (toolFeatureId != null)
                  'tool_feature_id': toolFeatureId,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Prompt F: creates a RevolveFeature from an existing SketchFeature's
  /// closed Profile, revolved around [axis] by [angle] degrees (O3a: an
  /// [AxisRefDto], sent as `axis`: a Sketch Line, an Origin axis, a straight
  /// or circular Body edge or a cylindrical face, lying in the sketch's plane) -
  /// mirrors [createExtrudeFeature] exactly, including [targetBodyIds]'
  /// Boss/Cut semantics (Boss: empty starts a brand-new Body; Cut: must be
  /// non-empty).
  Future<FeatureDto> createRevolveFeature(
    String partId, {
    required String sketchFeatureId,
    required AxisRefDto axis,
    required double angle,
    required String mode,
    List<String> targetBodyIds = const [],
    List<SketchEntityRefDto> profileRefs = const [],
    double? thickness,
    String? thicknessDirection,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/revolve-features'),
              headers: _headers,
              body: jsonEncode({
                'sketch_feature_id': sketchFeatureId,
                'axis': axis.toJson(),
                'angle': angle,
                'mode': mode,
                'target_body_ids': targetBodyIds,
                'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
                // Thin revolve: a wall of this thickness; omitted is the ordinary solid revolve.
                if (thickness != null) 'thickness': thickness,
                if (thickness != null && thicknessDirection != null) 'thickness_direction': thicknessDirection,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing RevolveFeature - any subset of
  /// [axis]/[angle]/[mode]/[targetBodyIds]/[profileRefs] may be supplied,
  /// mirroring [updateExtrudeFeature]'s omitted-vs-current-value convention.
  /// Used for the live-preview debounced re-solve.
  Future<FeatureDto> updateRevolveFeature(
    String partId,
    String featureId, {
    AxisRefDto? axis,
    double? angle,
    String? mode,
    List<String>? targetBodyIds,
    List<SketchEntityRefDto>? profileRefs,
    double? thickness,
    String? thicknessDirection,
    // Back to a solid revolve: sends an explicit `thickness: null` (omitted keeps the stored value).
    bool clearThickness = false,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/revolve-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (axis != null) 'axis': axis.toJson(),
                if (angle != null) 'angle': angle,
                if (mode != null) 'mode': mode,
                if (targetBodyIds != null) 'target_body_ids': targetBodyIds,
                if (profileRefs != null)
                  'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
                if (thickness != null || clearThickness) 'thickness': thickness,
                if (thicknessDirection != null) 'thickness_direction': thicknessDirection,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Lays a sketch on a curved face (`POST .../wrap-features`). An empty [profileRefs] is every shape of the sketch. A refusal is a 422
  /// whose `detail` carries a `type` (`wrap_...`) and a `message` for the user.
  Future<FeatureDto> createWrapFeature(
    String partId, {
    required String sketchFeatureId,
    required SubShapeRefDto faceRef,
    required String output,
    required double height,
    List<SketchEntityRefDto> profileRefs = const [],
    bool otherSide = false,
    double turnDegrees = 0,
    bool mirrored = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/wrap-features'),
              headers: _headers,
              body: jsonEncode({
                'sketch_feature_id': sketchFeatureId,
                'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
                'face_ref': faceRef.toJson(),
                'output': output,
                'height': height,
                'other_side': otherSide,
                'turn_degrees': turnDegrees,
                'mirrored': mirrored,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update of a WrapFeature: what is omitted keeps its value. The sketch cannot be changed.
  Future<FeatureDto> updateWrapFeature(
    String partId,
    String featureId, {
    SubShapeRefDto? faceRef,
    String? output,
    double? height,
    List<SketchEntityRefDto>? profileRefs,
    bool? otherSide,
    double? turnDegrees,
    bool? mirrored,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/wrap-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (profileRefs != null) 'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
                if (faceRef != null) 'face_ref': faceRef.toJson(),
                if (output != null) 'output': output,
                if (height != null) 'height': height,
                if (otherSide != null) 'other_side': otherSide,
                if (turnDegrees != null) 'turn_degrees': turnDegrees,
                if (mirrored != null) 'mirrored': mirrored,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// The 3D sketch of an AI plan's `sketch_3d` step, which the server builds from the step as written. Here rather than on
  /// `Sketch3DApi` so that, on a rolled-back Part, it goes in at the bar with the plan's other features ([insertBeforeProvider]).
  Future<FeatureDto> createAiSketch3DFeature(String partId, Map<String, dynamic> step) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/ai-sketch-3d-features'),
              headers: _headers,
              body: jsonEncode(step),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// The frame of an AI plan's `fabrication` step, whose `sketch` is by now the 3D sketch feature's id. `memberBodies`: the
  /// body ids of each line's member, by line id, the piece from the line's start first.
  Future<({String id, Map<String, List<String>> memberBodies})> createAiFabricationFeature(
    String partId,
    Map<String, dynamic> step,
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/ai-fabrication-features'),
              headers: _headers,
              body: jsonEncode(step),
            ),
        (body) {
          final json = body as Map<String, dynamic>;
          return (
            id: json['id'] as String,
            memberBodies: {
              for (final e in (json['member_bodies'] as Map<String, dynamic>).entries) e.key: (e.value as List).cast<String>(),
            },
          );
        },
      );

  /// The section catalogue (`GET /document/sections`) as it is sent, for the AI's prompt (`ai_section_summary.dart`).
  Future<Map<String, dynamic>> sectionCatalogueForPrompt({Duration? timeout}) => _send(
        () => _httpClient.get(_uri('/document/sections'), headers: _headers),
        (body) => body as Map<String, dynamic>,
        timeout: timeout,
      );

  /// Creates a SweepFeature from an existing SketchFeature's closed Profile,
  /// swept along [pathRefs] (an *ordered* list of path segments, each
  /// independently naming a Sketch entity, a Body edge, or a Curve feature,
  /// and each possibly naming a different Sketch - confirmed decision, see
  /// the backend's `SweepFeature` docstring) - mirrors [createRevolveFeature]
  /// exactly, substituting [pathRefs] for [axisRef]/`angle`.
  Future<FeatureDto> createSweepFeature(
    String partId, {
    required String sketchFeatureId,
    required List<PathRefDto> pathRefs,
    required String mode,
    List<String> targetBodyIds = const [],
    List<SketchEntityRefDto> profileRefs = const [],
    double? thickness,
    String? thicknessDirection,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/sweep-features'),
              headers: _headers,
              body: jsonEncode({
                'sketch_feature_id': sketchFeatureId,
                'path_refs': pathRefs.map((r) => r.toJson()).toList(),
                'mode': mode,
                'target_body_ids': targetBodyIds,
                'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
                // Thin sweep: a wall of this thickness; omitted is the ordinary solid sweep.
                if (thickness != null) 'thickness': thickness,
                if (thickness != null && thicknessDirection != null) 'thickness_direction': thicknessDirection,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing SweepFeature - any subset of
  /// [pathRefs]/[mode]/[targetBodyIds]/[profileRefs] may be supplied,
  /// mirroring [updateRevolveFeature]'s omitted-vs-current-value
  /// convention. Used for the live-preview debounced re-solve. [restore] as in [updateExtrudeFeature].
  Future<FeatureDto> updateSweepFeature(
    String partId,
    String featureId, {
    List<PathRefDto>? pathRefs,
    String? mode,
    List<String>? targetBodyIds,
    List<SketchEntityRefDto>? profileRefs,
    double? thickness,
    bool clearThickness = false,
    String? thicknessDirection,
    bool restore = false,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/sweep-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (pathRefs != null) 'path_refs': pathRefs.map((r) => r.toJson()).toList(),
                if (mode != null) 'mode': mode,
                if (targetBodyIds != null) 'target_body_ids': targetBodyIds,
                if (profileRefs != null)
                  'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
                if (thickness != null || clearThickness) 'thickness': thickness,
                if (thicknessDirection != null) 'thickness_direction': thicknessDirection,
                if (restore) 'restore': true,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a LoftFeature between 2+ ordered [sections] - mirrors
  /// [createSweepFeature]'s exact shape, substituting [sections] for
  /// [pathRefs]/[sketchFeatureId] (a Loft has no single backing
  /// SketchFeature of its own - each section names its own). [thickness],
  /// if set, switches every section from a closed Profile to a single open
  /// chain and thickens the resulting lofted shell by that signed value
  /// instead of lofting directly into a solid (see the backend
  /// `LoftFeature.thickness`'s own docstring) - `null` (the default) is the
  /// ordinary closed-profile solid Loft.
  Future<FeatureDto> createLoftFeature(
    String partId, {
    required List<LoftSectionDto> sections,
    required String mode,
    bool ruled = false,
    List<String> targetBodyIds = const [],
    double? thickness,
    bool thinFromClosedProfile = false,
    List<List<PathRefDto>> guideCurves = const [],
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/loft-features'),
              headers: _headers,
              body: jsonEncode({
                'sections': sections.map((s) => s.toJson()).toList(),
                'mode': mode,
                'ruled': ruled,
                'target_body_ids': targetBodyIds,
                if (thickness != null) 'thickness': thickness,
                'thin_from_closed_profile': thinFromClosedProfile,
                'guide_curves': [
                  for (final guide in guideCurves) [for (final r in guide) r.toJson()],
                ],
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// `docs/lod-strategy/01-design.md` SS4/SS8 chunk 5: the 3D coarse
  /// analogue of [createLoftFeature], for a not-yet-created payload - a
  /// real but cheap two-section loft instead of the full N-section
  /// construction. Same params as [createLoftFeature] (mirrors it exactly),
  /// but nothing is persisted - no Feature is created, no Part state
  /// changes; the returned Bodies are tagged `source: 'coarse'` and use
  /// synthetic, session-local ids (`app.document.router.
  /// _COARSE_PREVIEW_BASE_ID`), never a real Feature's own body id.
  Future<List<BodyMeshDto>> previewLoftFeatureCoarse(
    String partId, {
    required List<LoftSectionDto> sections,
    required String mode,
    bool ruled = false,
    List<String> targetBodyIds = const [],
    double? thickness,
    List<List<PathRefDto>> guideCurves = const [],
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/loft-features/coarse-preview'),
              headers: _headers,
              body: jsonEncode({
                'sections': sections.map((s) => s.toJson()).toList(),
                'mode': mode,
                'ruled': ruled,
                'target_body_ids': targetBodyIds,
                if (thickness != null) 'thickness': thickness,
                'guide_curves': [
                  for (final guide in guideCurves) [for (final r in guide) r.toJson()],
                ],
              }),
            ),
        (body) =>
            (body as List).map((b) => BodyMeshDto.fromJson(b as Map<String, dynamic>)).toList(),
      );

  /// Partial update for an existing LoftFeature - any subset of
  /// [sections]/[mode]/[ruled]/[targetBodyIds]/[thickness]/[guideCurves]
  /// may be supplied, mirroring [updateSweepFeature]'s omitted-vs-current-
  /// value convention - including for [guideCurves]: omitting it keeps
  /// the Feature's current value, passing `[]` explicitly clears it back
  /// to "no guide curves" (see the backend `LoftFeatureUpdate.guide_curves`'s
  /// own docstring for why an empty list is itself meaningful here, unlike
  /// a bare omission). Used for the live-preview debounced
  /// re-solve.
  Future<FeatureDto> updateLoftFeature(
    String partId,
    String featureId, {
    List<LoftSectionDto>? sections,
    String? mode,
    bool? ruled,
    List<String>? targetBodyIds,
    double? thickness,
    bool? thinFromClosedProfile,
    List<List<PathRefDto>>? guideCurves,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/loft-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (sections != null) 'sections': sections.map((s) => s.toJson()).toList(),
                if (mode != null) 'mode': mode,
                if (ruled != null) 'ruled': ruled,
                if (targetBodyIds != null) 'target_body_ids': targetBodyIds,
                if (thickness != null) 'thickness': thickness,
                if (thinFromClosedProfile != null)
                  'thin_from_closed_profile': thinFromClosedProfile,
                if (guideCurves != null)
                  'guide_curves': [
                    for (final guide in guideCurves) [for (final r in guide) r.toJson()],
                  ],
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Where each closed section of loft [featureId] starts, one entry per section (null for a
  /// section with no seam). See [LoftSeamHandleDto].
  Future<List<LoftSeamHandleDto?>> getLoftSeamHandles(String partId, String featureId) => _send(
        () => _httpClient.get(
          _uri('/document/parts/$partId/loft-features/$featureId/seam-handles'),
          headers: _headers,
        ),
        (body) => [
          for (final entry in body as List)
            entry == null ? null : LoftSeamHandleDto.fromJson(entry as Map<String, dynamic>),
        ],
      );

  // --- Phase 1 surfacing package -------------------------------------------
  // Five new surface-producing tools (Planar/Revolve/Swept/Loft/Ruled
  // Surface) - each mirrors its solid-tool sibling's create/update pair
  // exactly (same field names/shapes, same `FeatureDto.fromJson` decode -
  // see `backend/app/document/schemas.py`'s own `PlanarSurfaceFeatureCreate`/
  // `RevolveSurfaceFeatureCreate`/`SweptSurfaceFeatureCreate`/
  // `LoftSurfaceFeatureCreate`/`RuledSurfaceFeatureCreate` for the exact wire
  // shape each was built against), minus `mode`/`target_body_ids` (none of
  // these five ever combine with an existing Body - always a brand-new,
  // standalone Surface).

  /// Creates a PlanarSurfaceFeature - the simplest of the five: a flat face
  /// straight from [sketchFeatureId]'s own closed Profile, no further
  /// parameters at all beyond which profile(s) to use.
  Future<FeatureDto> createPlanarSurfaceFeature(
    String partId, {
    required String sketchFeatureId,
    List<SketchEntityRefDto> profileRefs = const [],
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/planar-surface-features'),
              headers: _headers,
              body: jsonEncode({
                'sketch_feature_id': sketchFeatureId,
                'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing PlanarSurfaceFeature - mirrors
  /// [updateSurfaceFeature]'s omitted-vs-current-value convention, minus the
  /// fields a Planar Surface has no concept of at all.
  Future<FeatureDto> updatePlanarSurfaceFeature(
    String partId,
    String featureId, {
    String? sketchFeatureId,
    List<SketchEntityRefDto>? profileRefs,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/planar-surface-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (sketchFeatureId != null) 'sketch_feature_id': sketchFeatureId,
                if (profileRefs != null)
                  'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a RevolveSurfaceFeature - mirrors [createRevolveFeature] exactly,
  /// minus `mode`/`targetBodyIds` (always a brand-new, standalone Surface).
  Future<FeatureDto> createRevolveSurfaceFeature(
    String partId, {
    required String sketchFeatureId,
    required AxisRefDto axis,
    required double angle,
    List<SketchEntityRefDto> profileRefs = const [],
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/revolve-surface-features'),
              headers: _headers,
              body: jsonEncode({
                'sketch_feature_id': sketchFeatureId,
                'axis': axis.toJson(),
                'angle': angle,
                'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing RevolveSurfaceFeature - mirrors
  /// [updateRevolveFeature]'s omitted-vs-current-value convention, minus
  /// `mode`/`targetBodyIds`.
  Future<FeatureDto> updateRevolveSurfaceFeature(
    String partId,
    String featureId, {
    AxisRefDto? axis,
    double? angle,
    List<SketchEntityRefDto>? profileRefs,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/revolve-surface-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (axis != null) 'axis': axis.toJson(),
                if (angle != null) 'angle': angle,
                if (profileRefs != null)
                  'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a SweptSurfaceFeature - mirrors [createSweepFeature] exactly,
  /// minus `mode`/`targetBodyIds`.
  Future<FeatureDto> createSweptSurfaceFeature(
    String partId, {
    required String sketchFeatureId,
    required List<PathRefDto> pathRefs,
    List<SketchEntityRefDto> profileRefs = const [],
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/swept-surface-features'),
              headers: _headers,
              body: jsonEncode({
                'sketch_feature_id': sketchFeatureId,
                'path_refs': pathRefs.map((r) => r.toJson()).toList(),
                'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing SweptSurfaceFeature - mirrors
  /// [updateSweepFeature]'s omitted-vs-current-value convention, minus
  /// `mode`/`targetBodyIds`.
  Future<FeatureDto> updateSweptSurfaceFeature(
    String partId,
    String featureId, {
    List<PathRefDto>? pathRefs,
    List<SketchEntityRefDto>? profileRefs,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/swept-surface-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (pathRefs != null) 'path_refs': pathRefs.map((r) => r.toJson()).toList(),
                if (profileRefs != null)
                  'profile_refs': profileRefs.map((r) => r.toJson()).toList(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a LoftSurfaceFeature - mirrors [createLoftFeature] exactly,
  /// minus `mode`/`targetBodyIds`/`thickness` (a Loft Surface never thickens
  /// itself into a solid - see the backend `LoftSurfaceFeature`'s own
  /// docstring; a user wanting a solid chains Thicken afterward).
  Future<FeatureDto> createLoftSurfaceFeature(
    String partId, {
    required List<LoftSectionDto> sections,
    bool ruled = false,
    List<List<PathRefDto>> guideCurves = const [],
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/loft-surface-features'),
              headers: _headers,
              body: jsonEncode({
                'sections': sections.map((s) => s.toJson()).toList(),
                'ruled': ruled,
                'guide_curves': [
                  for (final guide in guideCurves) [for (final r in guide) r.toJson()],
                ],
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing LoftSurfaceFeature - mirrors
  /// [updateLoftFeature]'s omitted-vs-current-value convention (including for
  /// [guideCurves] - omitting keeps the current value, `[]` explicitly
  /// clears it), minus `mode`/`targetBodyIds`/`thickness`.
  Future<FeatureDto> updateLoftSurfaceFeature(
    String partId,
    String featureId, {
    List<LoftSectionDto>? sections,
    bool? ruled,
    List<List<PathRefDto>>? guideCurves,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/loft-surface-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (sections != null) 'sections': sections.map((s) => s.toJson()).toList(),
                if (ruled != null) 'ruled': ruled,
                if (guideCurves != null)
                  'guide_curves': [
                    for (final guide in guideCurves) [for (final r in guide) r.toJson()],
                  ],
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a RuledSurfaceFeature - exactly 2 [sections] (the backend's own
  /// `_validate_ruled_surface_sections` enforces this; this method just
  /// serializes whatever it's given), each a bare `{sketch_feature_id,
  /// profile_refs}` pair - no `reference_point`/`alignment_point` at all
  /// (see the backend `RuledSurfaceSectionSchema`'s own docstring), unlike
  /// [LoftSectionDto] which carries both. Reuses [LoftSectionDto] as the
  /// wire type anyway (both fields it doesn't need simply stay null/omitted
  /// via [LoftSectionDto.toJson]'s own `if != null` guards) rather than
  /// introducing a narrower DTO purely for this one endpoint.
  Future<FeatureDto> createRuledSurfaceFeature(
    String partId, {
    required List<LoftSectionDto> sections,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/ruled-surface-features'),
              headers: _headers,
              body: jsonEncode({
                'sections': [
                  for (final s in sections)
                    {'sketch_feature_id': s.sketchFeatureId, 'profile_refs': s.profileRefs.map((r) => r.toJson()).toList()},
                ],
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing RuledSurfaceFeature - mirrors
  /// [updateLoftSurfaceFeature]'s omitted-vs-current-value convention, minus
  /// every field a Ruled Surface has no concept of at all.
  Future<FeatureDto> updateRuledSurfaceFeature(
    String partId,
    String featureId, {
    List<LoftSectionDto>? sections,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/ruled-surface-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (sections != null)
                  'sections': [
                    for (final s in sections)
                      {'sketch_feature_id': s.sketchFeatureId, 'profile_refs': s.profileRefs.map((r) => r.toJson()).toList()},
                  ],
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  // --- Phase 2 surfacing package ---------------------------------------
  // Four new surface-consuming tools (Thicken/Knit Surfaces/Solid from
  // Surfaces/Offset Surface) - mirrors the Phase 1 block just above (same
  // `FeatureDto.fromJson` decode, same wire shape each was built against -
  // see `backend/app/document/schemas.py`'s own `ThickenFeatureCreate`/
  // `KnitSurfaceFeatureCreate`/`SolidFromSurfacesFeatureCreate`/
  // `OffsetSurfaceFeatureCreate` for the exact field names).

  /// Creates a ThickenFeature - thickens [surfaceFeatureId]'s own shell by
  /// [thickness] (nonzero - the backend's `_validate_thickness_nonzero`
  /// rejects 0) into a brand-new, standalone solid Body.
  Future<FeatureDto> createThickenFeature(
    String partId, {
    required String surfaceFeatureId,
    required double thickness,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/thicken-features'),
              headers: _headers,
              body: jsonEncode({
                'surface_feature_id': surfaceFeatureId,
                'thickness': thickness,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing ThickenFeature - mirrors
  /// [updatePlanarSurfaceFeature]'s omitted-vs-current-value convention.
  Future<FeatureDto> updateThickenFeature(
    String partId,
    String featureId, {
    String? surfaceFeatureId,
    double? thickness,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/thicken-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (surfaceFeatureId != null) 'surface_feature_id': surfaceFeatureId,
                if (thickness != null) 'thickness': thickness,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a KnitSurfaceFeature - sews 2+ [surfaceFeatureIds] into one
  /// Surface, no solidify (the backend's own `_validate_knit_surface_payload`
  /// enforces the 2+ minimum; this method just serializes whatever it's
  /// given).
  Future<FeatureDto> createKnitSurfaceFeature(
    String partId, {
    required List<String> surfaceFeatureIds,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/knit-surface-features'),
              headers: _headers,
              body: jsonEncode({'surface_feature_ids': surfaceFeatureIds}),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing KnitSurfaceFeature.
  Future<FeatureDto> updateKnitSurfaceFeature(
    String partId,
    String featureId, {
    List<String>? surfaceFeatureIds,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/knit-surface-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (surfaceFeatureIds != null) 'surface_feature_ids': surfaceFeatureIds,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a SolidFromSurfacesFeature - sews 2+ [surfaceFeatureIds] into a
  /// single watertight solid Body (a structured `not_watertight` 422 if the
  /// result isn't - see the backend `solid_from_surfaces` module's own
  /// docstring).
  Future<FeatureDto> createSolidFromSurfacesFeature(
    String partId, {
    required List<String> surfaceFeatureIds,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/solid-from-surfaces-features'),
              headers: _headers,
              body: jsonEncode({'surface_feature_ids': surfaceFeatureIds}),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing SolidFromSurfacesFeature.
  Future<FeatureDto> updateSolidFromSurfacesFeature(
    String partId,
    String featureId, {
    List<String>? surfaceFeatureIds,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/solid-from-surfaces-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (surfaceFeatureIds != null) 'surface_feature_ids': surfaceFeatureIds,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates an OffsetSurfaceFeature - offsets [source] (a Body face or an
  /// existing single-shell surface Feature) by [distance] along its own
  /// outward normal, into a brand-new, independent Surface.
  Future<FeatureDto> createOffsetSurfaceFeature(
    String partId, {
    required OffsetSourceRefDto source,
    required double distance,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/offset-surface-features'),
              headers: _headers,
              body: jsonEncode({
                'source': source.toJson(),
                'distance': distance,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing OffsetSurfaceFeature.
  Future<FeatureDto> updateOffsetSurfaceFeature(
    String partId,
    String featureId, {
    OffsetSourceRefDto? source,
    double? distance,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/offset-surface-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (source != null) 'source': source.toJson(),
                if (distance != null) 'distance': distance,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// C2/C3/C4/C5: creates a CreatePlaneFeature of any of the six
  /// `planeType`s - exactly one combination of ([faceRefs], [offset])
  /// [OFFSET_FACE: one entry; MIDPLANE: two], ([lineRef], [pointRef]),
  /// ([edgeRef], [vertexRef]), ([faceRefs] one entry, [vertexRef]), or
  /// ([pointRefs], three entries) should be supplied, matching [planeType];
  /// the backend validates this combination and rejects a malformed one
  /// (see `_validate_create_plane_payload`), this method just serializes
  /// whatever it's given. Each [faceRefs] entry is a [PlaneRefDto] (C5) - a
  /// Body face, a fixed reference plane, or an existing Plane.
  Future<FeatureDto> createCreatePlaneFeature(
    String partId, {
    required String planeType,
    List<PlaneRefDto> faceRefs = const [],
    double? offset,
    SketchEntityRefDto? lineRef,
    SketchEntityRefDto? pointRef,
    // `normal_to_line_at_point` on a 3D sketch: its line and one of its ends, instead of [lineRef] and [pointRef].
    Sketch3DEntityRefDto? sketch3DLineRef,
    Sketch3DEntityRefDto? sketch3DPointRef,
    SubShapeRefDto? edgeRef,
    SubShapeRefDto? vertexRef,
    List<PointRefDto> pointRefs = const [],
    // Curve features: `normal_to_curve_feature_at_parameter`'s own pair -
    // a Curve feature id plus a 0-1 arc-length fraction along it.
    String? curveFeatureId,
    double? curveParameter,
    // `square_to_line`: [along] and one of [through], [atFraction] or [atDistance] (see [FeatureDto.along]).
    PathRefDto? along,
    PointRefDto? through,
    double? atFraction,
    double? atDistance,
    bool fromEnd = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/create-plane-features'),
              headers: _headers,
              body: jsonEncode({
                'plane_type': planeType,
                if (faceRefs.isNotEmpty) 'face_refs': faceRefs.map((r) => r.toJson()).toList(),
                if (offset != null) 'offset': offset,
                if (lineRef != null) 'line_ref': lineRef.toJson(),
                if (pointRef != null) 'point_ref': pointRef.toJson(),
                if (sketch3DLineRef != null) 'sketch_3d_line_ref': sketch3DLineRef.toJson(),
                if (sketch3DPointRef != null) 'sketch_3d_point_ref': sketch3DPointRef.toJson(),
                if (edgeRef != null) 'edge_ref': edgeRef.toJson(),
                if (vertexRef != null) 'vertex_ref': vertexRef.toJson(),
                if (pointRefs.isNotEmpty) 'point_refs': pointRefs.map((r) => r.toJson()).toList(),
                if (curveFeatureId != null) 'curve_feature_id': curveFeatureId,
                if (curveParameter != null) 'curve_parameter': curveParameter,
                if (along != null) 'along': along.toJson(),
                if (through != null) 'through': through.toJson(),
                if (atFraction != null) 'at_fraction': atFraction,
                if (atDistance != null) 'at_distance': atDistance,
                if (fromEnd) 'from_end': true,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing CreatePlaneFeature - same omitted-vs-
  /// current-value convention as [updateExtrudeFeature]; `plane_type`
  /// itself is never sent (see the backend's `CreatePlaneFeatureUpdate`).
  /// [extent] is its drawn size ([FeatureDto.extent]); [fitExtent] has the
  /// server pick one again.
  Future<FeatureDto> updateCreatePlaneFeature(
    String partId,
    String featureId, {
    List<PlaneRefDto>? faceRefs,
    double? offset,
    SketchEntityRefDto? lineRef,
    SketchEntityRefDto? pointRef,
    SubShapeRefDto? edgeRef,
    SubShapeRefDto? vertexRef,
    List<PointRefDto>? pointRefs,
    String? curveFeatureId,
    double? curveParameter,
    // `square_to_line`. Naming one of [through], [atFraction] and [atDistance] lets go of the other two.
    PathRefDto? along,
    PointRefDto? through,
    double? atFraction,
    double? atDistance,
    bool? fromEnd,
    // Puts back values the plane had (Cancel): the server asks nothing of them.
    bool restore = false,
    List<double>? extent,
    bool fitExtent = false,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/create-plane-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (faceRefs != null) 'face_refs': faceRefs.map((r) => r.toJson()).toList(),
                if (offset != null) 'offset': offset,
                if (lineRef != null) 'line_ref': lineRef.toJson(),
                if (pointRef != null) 'point_ref': pointRef.toJson(),
                if (edgeRef != null) 'edge_ref': edgeRef.toJson(),
                if (vertexRef != null) 'vertex_ref': vertexRef.toJson(),
                if (pointRefs != null) 'point_refs': pointRefs.map((r) => r.toJson()).toList(),
                if (curveFeatureId != null) 'curve_feature_id': curveFeatureId,
                if (curveParameter != null) 'curve_parameter': curveParameter,
                if (along != null) 'along': along.toJson(),
                if (through != null) 'through': through.toJson(),
                if (atFraction != null) 'at_fraction': atFraction,
                if (atDistance != null) 'at_distance': atDistance,
                if (fromEnd != null) 'from_end': fromEnd,
                if (restore) 'restore': true,
                if (extent != null) 'extent': extent,
                if (fitExtent) 'fit_extent': true,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a CurveFeature - either a `"helix"` ([axisRef]/[radius]/[segments] (each `{pitch, turns}`)/
  /// [rightHanded], tapered by [endRadius] or [taperAngleDegrees] - not both) or an `"intersection"` curve ([sketchFeatureIdA]/
  /// [sketchFeatureIdB], each Sketch's whole closed profile or open chain -
  /// see the backend `CurveFeature`'s own docstring for why `profile_refs_a`/
  /// `_b` aren't exposed here yet: v1 only supports a Sketch with exactly
  /// one profile/chain, so there is nothing to disambiguate).
  Future<FeatureDto> createCurveFeature(
    String partId, {
    required String curveType,
    PlaneRefDto? axisRef,
    double? radius,
    double? endRadius,
    double? taperAngleDegrees,
    List<({double pitch, double turns})> segments = const [],
    List<({double at, double pitch})> pitchPoints = const [],
    bool rightHanded = true,
    String? sketchFeatureIdA,
    String? sketchFeatureIdB,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/curve-features'),
              headers: _headers,
              body: jsonEncode({
                'curve_type': curveType,
                if (axisRef != null) 'axis_ref': axisRef.toJson(),
                if (radius != null) 'radius': radius,
                if (endRadius != null) 'end_radius': endRadius,
                if (taperAngleDegrees != null) 'taper_angle_degrees': taperAngleDegrees,
                if (segments.isNotEmpty)
                  'segments': [
                    for (final s in segments) {'pitch': s.pitch, 'turns': s.turns},
                  ],
                if (pitchPoints.isNotEmpty)
                  'pitch_points': [
                    for (final p in pitchPoints) {'at': p.at, 'pitch': p.pitch},
                  ],
                'right_handed': rightHanded,
                if (sketchFeatureIdA != null) 'sketch_feature_id_a': sketchFeatureIdA,
                if (sketchFeatureIdB != null) 'sketch_feature_id_b': sketchFeatureIdB,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a Spring feature (a compression spring as one Body) standing on [planeRef] (null: the
  /// XY plane) - see [SpringDto].
  Future<FeatureDto> createSpringFeature(String partId, SpringDto spring, {PlaneRefDto? planeRef}) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/spring-features'),
              headers: _headers,
              body: jsonEncode({
                ...spring.toJson(),
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Replaces a Spring feature's numbers (its plane stays unless [planeRef] is given).
  Future<FeatureDto> updateSpringFeature(String partId, String featureId, SpringDto spring,
          {PlaneRefDto? planeRef}) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/spring-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                ...spring.toJson(),
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing CurveFeature - `curve_type` itself is
  /// never sent (see the backend's `CurveFeatureUpdate`). [clearEndRadius] sends an explicit null
  /// `end_radius` (back to a constant radius); omitting it keeps the stored taper.
  Future<FeatureDto> updateCurveFeature(
    String partId,
    String featureId, {
    PlaneRefDto? axisRef,
    double? radius,
    double? endRadius,
    double? taperAngleDegrees,
    List<({double pitch, double turns})>? segments,
    List<({double at, double pitch})>? pitchPoints,
    bool? rightHanded,
    bool clearEndRadius = false,
    String? sketchFeatureIdA,
    String? sketchFeatureIdB,
    // Intersection: a re-picked Sketch drops that side's old profile refs (they named entities of the old Sketch).
    bool clearProfileRefsA = false,
    bool clearProfileRefsB = false,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/curve-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (axisRef != null) 'axis_ref': axisRef.toJson(),
                if (radius != null) 'radius': radius,
                if (endRadius != null || clearEndRadius) 'end_radius': endRadius,
                if (taperAngleDegrees != null) 'taper_angle_degrees': taperAngleDegrees,
                if (segments != null)
                  'segments': [
                    for (final s in segments) {'pitch': s.pitch, 'turns': s.turns},
                  ],
                if (pitchPoints != null)
                  'pitch_points': [
                    for (final p in pitchPoints) {'at': p.at, 'pitch': p.pitch},
                  ],
                if (rightHanded != null) 'right_handed': rightHanded,
                if (sketchFeatureIdA != null) 'sketch_feature_id_a': sketchFeatureIdA,
                if (sketchFeatureIdB != null) 'sketch_feature_id_b': sketchFeatureIdB,
                if (clearProfileRefsA) 'profile_refs_a': const [],
                if (clearProfileRefsB) 'profile_refs_b': const [],
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Creates a FillSurfaceFeature - a single surface filling the closed loop
  /// formed by 2-4 boundary curves. v1 client scope: boundaries come from
  /// already-selected Sketch entities ([sketchBoundaryRefs]) and/or existing
  /// Curve features ([curveFeatureBoundaryIds]) picked from a list - a Body
  /// edge boundary (the backend's own `edge_ref` case) has no picker UI yet.
  Future<FeatureDto> createFillSurfaceFeature(
    String partId, {
    List<PathRefDto> sketchBoundaryRefs = const [],
    List<String> curveFeatureBoundaryIds = const [],
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/fill-surface-features'),
              headers: _headers,
              body: jsonEncode({
                'boundary_refs': [
                  ...sketchBoundaryRefs.map((r) => r.toJson()),
                  ...curveFeatureBoundaryIds.map((id) => {'curve_feature_id': id}),
                ],
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Partial update for an existing FillSurfaceFeature - replaces the whole
  /// boundary set (mirrors [createFillSurfaceFeature]'s own field shape).
  Future<FeatureDto> updateFillSurfaceFeature(
    String partId,
    String featureId, {
    List<PathRefDto>? sketchBoundaryRefs,
    List<String>? curveFeatureBoundaryIds,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/fill-surface-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (sketchBoundaryRefs != null || curveFeatureBoundaryIds != null)
                  'boundary_refs': [
                    ...(sketchBoundaryRefs ?? const []).map((r) => r.toJson()),
                    ...(curveFeatureBoundaryIds ?? const []).map((id) => {'curve_feature_id': id}),
                  ],
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  Future<void> deleteFeature(String partId, String featureId) => _send(
        () => _httpClient.delete(_uri('/document/parts/$partId/features/$featureId'), headers: _headers),
        (_) {},
      );

  /// Deletes [featureId] and every Feature after it in the Part's ordered
  /// list (plus each deleted SketchFeature's underlying Sketch) - distinct
  /// from [deleteFeature], which only ever removes a single, unlocked,
  /// last Feature. Callers must confirm with the user before calling this:
  /// it has no single-Feature mode.
  Future<CascadeDeleteResultDto> cascadeDeleteFeature(String partId, String featureId) => _send(
        () => _httpClient.delete(
              _uri('/document/parts/$partId/features/$featureId/cascade'),
              headers: _headers,
            ),
        (body) => CascadeDeleteResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// On-device feedback: read-only preview of exactly which Feature ids
  /// [cascadeDeleteFeature] would remove - the real dependency-graph
  /// cascade, not "everything after this one in the list" (a stale
  /// assumption [PartScreen._cascadeDeleteFeature] used to bake into its
  /// own confirmation dialog before this existed). Mutates nothing.
  Future<List<String>> previewCascadeDelete(String partId, String featureId) => _send(
        () => _httpClient.get(
              _uri('/document/parts/$partId/features/$featureId/cascade-preview'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['feature_ids'] as List).cast<String>(),
      );

  /// AI Modelling workstream 5 (`docs/ai-modelling/05-backend-plan-
  /// validation.md`): given [partId] (a real, currently-stored Part - see
  /// `00-conventions.md`'s "v1 always starts a fresh Part") and [planJson]
  /// (workstream 3's locked plan schema - `AiGenerationPlan.toJson()`,
  /// `client/lib/ai/ai_plan.dart`, unmodified), reports whether each step
  /// would resolve successfully without creating or persisting anything
  /// against this Part. [planJson] is a plain `Map` rather than a typed
  /// `AiGenerationPlan` parameter so this file never has to import `ai/` -
  /// the caller (workstream 2's `AiModellingScreen`) does the one call to
  /// `.toJson()`.
  /// [disabledKinds] (AI Settings -> Tools toggle enforcement): plan-step
  /// `kind` strings currently turned off - merged into the request as
  /// `disabled_kinds` so the backend rejects any step of that kind with a
  /// structured `kind_disabled` error, rather than relying on the system
  /// prompt alone to keep the LLM from proposing it. Empty (the default)
  /// disables nothing, identical to every caller before this parameter
  /// existed.
  Future<AiPlanValidateResultDto> validateAiPlan(
    String partId,
    Map<String, dynamic> planJson, {
    Set<String> disabledKinds = const {},
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/ai-plan/validate'),
              headers: _headers,
              body: jsonEncode({
                ...planJson,
                if (disabledKinds.isNotEmpty) 'disabled_kinds': disabledKinds.toList(),
              }),
            ),
        (body) => AiPlanValidateResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// Bug fix (post-C4): [hiddenFeatureIds] and [rollbackExcludedFeatureIds]
  /// are two deliberately separate sets, both re-sent on every fetch, both
  /// purely client-side and never persisted on the backend - see
  /// `app.document.router.get_part_mesh`'s own docstring for the full
  /// incident writeup of why conflating them (as this method originally
  /// did, under the single `hiddenFeatureIds` name) broke Create Plane.
  ///
  /// [hiddenFeatureIds] is `PartScreen._hiddenFeatureIds` - plain Hide/Show,
  /// purely cosmetic: every Body is still fully computed against the
  /// Part's real, unmodified history, so a Plane anchored to a hidden
  /// Body's face (and anything built on that Plane) keeps resolving
  /// normally; a hidden Body is just dropped from *this response*
  /// afterward.
  ///
  /// [rollbackExcludedFeatureIds] is B4 true-rollback's own "pretend these
  /// Features (and hence anything depending on them) don't exist yet"
  /// state (`PartScreen._rollbackExcludedFeatureIds`) - still genuinely
  /// excluded from the backend's recompute, so a downstream Feature
  /// correctly fails to resolve if what it depends on is being edited out
  /// from under it.
  ///
  /// Both are encoded as repeated query parameters
  /// (`?hidden_feature_ids=a&rollback_excluded_feature_ids=b`) matching
  /// FastAPI's `Query(default=[])` parsing on the other end.
  ///
  /// Prompt A3: parses the array-of-Bodies response Prompt A1 introduced -
  /// the top-level JSON is now a `List`, not a single object.
  ///
  /// [meshQuality]: the Polygon Resolution slider's current value (see
  /// [ViewPreferences.meshQuality]) - `null` (the default) omits the
  /// `quality` query param entirely, so the backend falls back to its own
  /// unparameterized `DEFAULT_MESH_QUALITY`, byte-for-byte the same
  /// tessellation every caller got before this param existed.
  /// `docs/lod-strategy/01-design.md` SS4: [tier] = `'coarse'` asks for the
  /// fast, real-but-low-fidelity stand-in geometry the backend's coarse
  /// builders produce for a coarse-eligible Feature (Gear/BevelGear/
  /// BevelPair/GearChain/PlanetaryGear/Pattern/Loft) instead of every
  /// Body's own full-detail construction - the response is filtered down to
  /// only those Bodies (`coarse_eligible_feature_ids`), each tagged
  /// `source: 'coarse'`. `'full'` (the default) is byte-for-byte the same
  /// request this method always sent before `tier` existed.
  ///
  /// Once an answer is here, a server that lists `mesh.changed` is asked for the changed meshes only ([PartMeshStore]). A caller sees no
  /// difference, except that [BodyMeshDto.mesh] of an unchanged body is the same object as last time.
  Future<List<BodyMeshDto>> getPartMesh(
    String partId, {
    List<String> hiddenFeatureIds = const [],
    List<String> rollbackExcludedFeatureIds = const [],
    double? meshQuality,
    String tier = 'full',
  }) async {
    final place = '${ApiConfig.baseUrl} ${ApiConfig.sessionId} $partId';
    final held = _partMeshes.at(place);
    final uri = _uri('/document/parts/$partId/mesh');
    final asked = <String, Object>{
      if (hiddenFeatureIds.isNotEmpty) 'hidden_feature_ids': hiddenFeatureIds,
      if (rollbackExcludedFeatureIds.isNotEmpty) 'rollback_excluded_feature_ids': rollbackExcludedFeatureIds,
      if (meshQuality != null) 'quality': meshQuality,
      if (tier != 'full') 'tier': tier,
    };
    List<BodyMeshDto> read(dynamic body) =>
        [for (final b in body as List) BodyMeshDto.fromJson(b as Map<String, dynamic>, held: held)];

    List<BodyMeshDto>? bodies;
    if (held.isNotEmpty && await _serverOffers('mesh.changed')) {
      try {
        bodies = await _send<List<BodyMeshDto>>(
          () => _httpClient.post(uri, headers: _headers, body: jsonEncode({...asked, 'known': held.keys.toList()})),
          read,
        );
      } on ApiException catch (e) {
        // An older server was started at this address since it was asked what it can do.
        if (e.statusCode != 405) rethrow;
        _offered = null;
      }
    }
    bodies ??= await _send<List<BodyMeshDto>>(
      () => _httpClient.get(
        asked.isEmpty
            ? uri
            : uri.replace(queryParameters: {for (final e in asked.entries) e.key: e.value is List ? e.value : '${e.value}'}),
        headers: _headers,
      ),
      read,
    );
    _partMeshes.keep(place, bodies);
    return bodies;
  }

  final PartMeshStore _partMeshes = PartMeshStore();

  /// Assembly support (`docs/assembly-scope.md` Phase 2): `GET /document
  /// /parts/{part_id}/assembly-mesh` - everything visible in [partId]'s own
  /// assembly scene: its own local bodies (like [getPartMesh]) *and* every
  /// Occurrence's resolved geometry, recursively, with world transforms
  /// already composed down from the root. Requires the full multi-file
  /// graph to already be composed into this session's Document first (see
  /// `client/lib/assembly/assembly_graph_composer.dart` - resolve every
  /// referenced `.didsa` file, then [importNative] the composed payload,
  /// *then* call this). An Occurrence whose target file hasn't been
  /// composed/loaded yet is silently skipped by the backend, not an error -
  /// every sibling that is resolved still renders.
  Future<AssemblyMeshDto> getAssemblyMesh(
    String partId, {
    double? meshQuality,
  }) =>
      _send(
        () => _httpClient.get(
              _uri('/document/parts/$partId/assembly-mesh').replace(
                queryParameters: meshQuality == null ? null : {'quality': meshQuality.toString()},
              ),
              headers: _headers,
            ),
        (body) => AssemblyMeshDto.fromJson(body as Map<String, dynamic>),
      );

  /// Assembly support: `GET /document/parts/{part_id}/occurrences` - the
  /// Assembly tree's own "components" list for [partId], full detail
  /// (unlike [PartDto.occurrenceIds], ids only).
  Future<List<OccurrenceDto>> listOccurrences(String partId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId/occurrences'), headers: _headers),
        (body) => (body as List).map((o) => OccurrenceDto.fromJson(o as Map<String, dynamic>)).toList(),
      );

  /// `GET /document/parts/{part_id}/assembly-tree` - the whole hierarchy below [partId] in one call
  /// (`docs/assembly-tree/spec.md`). [status] is off by default because it is slow on big trees (the first call builds the placed Parts'
  /// bodies): ask for the structure first, then again with `status: true` in the background and merge the answer in. [maxDepth] and
  /// [maxNodes] are sent only when given (the server's defaults are 32 and 10000).
  Future<AssemblyTreeResponseDto> getAssemblyTree(String partId, {bool status = false, int? maxDepth, int? maxNodes}) => _send(
        () => _httpClient.get(
          _uri('/document/parts/$partId/assembly-tree').replace(
            queryParameters: (status || maxDepth != null || maxNodes != null)
                ? {
                    if (status) 'status': 'true',
                    if (maxDepth != null) 'max_depth': '$maxDepth',
                    if (maxNodes != null) 'max_nodes': '$maxNodes',
                  }
                : null,
          ),
          headers: _headers,
        ),
        (body) => AssemblyTreeResponseDto.fromJson(body as Map<String, dynamic>),
      );

  /// Bug report 2026-10-14, item 7: `GET /document/parts/{part_id}/constraint-status`
  /// - the Assembly tree's per-row constraint badge. An occurrence whose mates
  /// the backend could not resolve is simply absent from the map.
  Future<Map<String, ConstraintStatusDto>> getConstraintStatus(String partId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId/constraint-status'), headers: _headers),
        (body) => {
          for (final entry in (body as Map<String, dynamic>).entries)
            entry.key: ConstraintStatusDto.fromJson(entry.value as Map<String, dynamic>),
        },
      );

  /// Assembly support Phase 5: `PATCH /document/parts/{part_id}/occurrences/
  /// {occurrence_id}` - the Move/Rotate gizmo's own persistence call, and
  /// the first mutation endpoint an Occurrence has ever had (every other
  /// field - `hidden`/`suppressed`/`name_override` - still has no mutation
  /// path; see `docs/assembly-scope.md` §2e/§5). Whole-value replace, not a
  /// partial delta - the gizmo always computes and sends its own full
  /// resulting [transform].
  Future<OccurrenceDto> updateOccurrenceTransform(
    String partId,
    String occurrenceId,
    RigidTransformDto transform,
  ) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/occurrences/$occurrenceId'),
              headers: _headers,
              body: jsonEncode({'transform': transform.toJson()}),
            ),
        (body) => OccurrenceDto.fromJson(body as Map<String, dynamic>),
      );

  /// Assembly support Phase 8 (`docs/assembly-scope.md` §2k): `PATCH
  /// /document/parts/{part_id}/occurrences/{occurrence_id}` with only
  /// `hidden` set - the AI plan pipeline's `hide_component`/
  /// `isolate_component` steps' own persistence call. A separate method from
  /// [updateOccurrenceTransform] (rather than an optional param there) so
  /// neither call site has to reason about the other field at all - see
  /// `OccurrenceTransformUpdate`'s own docstring for why both are now
  /// independently omittable server-side.
  Future<OccurrenceDto> updateOccurrenceHidden(
    String partId,
    String occurrenceId,
    bool hidden,
  ) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/occurrences/$occurrenceId'),
              headers: _headers,
              body: jsonEncode({'hidden': hidden}),
            ),
        (body) => OccurrenceDto.fromJson(body as Map<String, dynamic>),
      );

  /// Assembly testing bug fix: `PATCH /document/parts/{part_id}/occurrences/
  /// {occurrence_id}` with only `fixed` set - mirrors [updateOccurrenceHidden]
  /// exactly, the Component context menu's own Fix/Float entry's persistence
  /// call. Sending `fixed: true` on an Occurrence with a pending `transform`
  /// change of its own is never done from this method (it only ever sends
  /// `fixed`), so the backend's own "transform+fixed together" 422
  /// (`occurrence_is_fixed`) never applies to a call made through here.
  Future<OccurrenceDto> updateOccurrenceFixed(
    String partId,
    String occurrenceId,
    bool fixed,
  ) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/occurrences/$occurrenceId'),
              headers: _headers,
              body: jsonEncode({'fixed': fixed}),
            ),
        (body) => OccurrenceDto.fromJson(body as Map<String, dynamic>),
      );

  /// Bug report (assembly testing): `PATCH /document/parts/{part_id}/
  /// occurrences/{occurrence_id}` with only `color` set - mirrors
  /// [updateOccurrenceHidden]/[updateOccurrenceFixed] exactly, the Assembly
  /// tree's own colour-disc row's persistence call. [hex] is a `"#RRGGBB"`
  /// string to set a real override, or `''` (empty string) to explicitly
  /// clear it back to "no override" - the same tri-state
  /// `OccurrenceTransformUpdate.color` documents on the backend (`null`
  /// isn't reachable through this method's own non-nullable [hex] param,
  /// matching how [updateOccurrenceHidden]/[updateOccurrenceFixed] each
  /// only ever send their own one field to begin with).
  Future<OccurrenceDto> updateOccurrenceColor(
    String partId,
    String occurrenceId,
    String hex,
  ) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/occurrences/$occurrenceId'),
              headers: _headers,
              body: jsonEncode({'color': hex}),
            ),
        (body) => OccurrenceDto.fromJson(body as Map<String, dynamic>),
      );

  /// Save/project overhaul Phase 2 (`docs/save-project-overhaul-scope.md`
  /// §3.2): `PATCH /document/parts/{part_id}/occurrences/{occurrence_id}`
  /// with only `name_override` set - mirrors [updateOccurrenceColor] exactly,
  /// the assembly tree's own Rename action's persistence call. [name] is a
  /// non-empty display name to set, or `''` (empty string) to explicitly
  /// clear it back to falling through to [OccurrenceDto.externalRef]'s file
  /// basename/the "Component N" ordinal (`occurrenceDisplayName`) - same
  /// tri-state as [updateOccurrenceColor]'s own [hex] param.
  Future<OccurrenceDto> updateOccurrenceName(
    String partId,
    String occurrenceId,
    String name,
  ) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/occurrences/$occurrenceId'),
              headers: _headers,
              body: jsonEncode({'name_override': name}),
            ),
        (body) => OccurrenceDto.fromJson(body as Map<String, dynamic>),
      );

  /// Assembly-audit gap `[27]` (`docs/assembly-scope.md`): `DELETE
  /// /document/parts/{part_id}/occurrences/{occurrence_id}` - the first
  /// delete an Occurrence has ever had. Cascades server-side: any Mate/
  /// ComponentPattern referencing [occurrenceId] is removed too (see the
  /// endpoint's own docstring) - the caller is expected to have already
  /// warned the user which ones, via [partId]'s already-loaded Mates/
  /// ComponentPatterns lists, before calling this.
  Future<void> deleteOccurrence(String partId, String occurrenceId) => _send(
        () => _httpClient.delete(
              _uri('/document/parts/$partId/occurrences/$occurrenceId'),
              headers: _headers,
            ),
        (_) {},
      );

  /// Assembly-audit gap `[27]` (`docs/assembly-scope.md`): `POST
  /// /document/parts/{part_id}/occurrences` - restores a fully-known
  /// [OccurrenceDto] (its own [OccurrenceDto.toRestoreJson]) onto [partId],
  /// preserving its exact `id` (unlike [createMate]/[createComponentPattern],
  /// both server-generated-id creates) - this endpoint's own first and only
  /// caller is Assembly-lens "Undo" right after [deleteOccurrence], so any
  /// cascade-deleted Mate/ComponentPattern captured before the delete can
  /// correctly re-point at the exact same Occurrence id once restored.
  /// Throws [ApiException] (409) if [occurrence]'s own `id` already names a
  /// live Occurrence on [partId].
  ///
  /// D4 (spec section 15, items D1-8 and D1-9): [folderId] puts the restored occurrence back in that user folder of [partId] (a folder deleted
  /// since is ignored by the backend) and [before] back just before that occurrence (the one that followed it), so the level's order and a
  /// folder's place come back. Each is sent only when given.
  Future<OccurrenceDto> createOccurrence(String partId, OccurrenceDto occurrence, {String? folderId, String? before}) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/occurrences'),
              headers: _headers,
              body: jsonEncode({
                ...occurrence.toRestoreJson(),
                if (folderId != null) 'folder_id': folderId,
                if (before != null) 'before': before,
              }),
            ),
        (body) => OccurrenceDto.fromJson(body as Map<String, dynamic>),
      );

  /// D4 (#18, spec section 15): `POST /parts/{owner}/tree-folders` - a user folder in the level of [ownerPartId] (the root's Part, or an
  /// assembly node's `resolved_part_id`) holding [occurrenceIds] (taken out of any other folder of that Part). Answers the folder, with the
  /// id the server minted.
  Future<AssemblyTreeFolderDto> createTreeFolder(String ownerPartId, {required String name, List<String> occurrenceIds = const []}) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$ownerPartId/tree-folders'),
              headers: _headers,
              body: jsonEncode({'name': name, 'occurrence_ids': occurrenceIds}),
            ),
        (body) => AssemblyTreeFolderDto.fromJson(body as Map<String, dynamic>),
      );

  /// D4: `PATCH /parts/{owner}/tree-folders/{id}` - a new [name] and / or the whole member list [occurrenceIds] (an omitted one is unchanged).
  Future<AssemblyTreeFolderDto> updateTreeFolder(String ownerPartId, String folderId, {String? name, List<String>? occurrenceIds}) => _send(
        () => _httpClient.patch(
              _uri('/document/parts/$ownerPartId/tree-folders/$folderId'),
              headers: _headers,
              body: jsonEncode({
                if (name != null) 'name': name,
                if (occurrenceIds != null) 'occurrence_ids': occurrenceIds,
              }),
            ),
        (body) => AssemblyTreeFolderDto.fromJson(body as Map<String, dynamic>),
      );

  /// D4: `DELETE /parts/{owner}/tree-folders/{id}` - the folder goes; its members stay where they are in the level.
  Future<void> deleteTreeFolder(String ownerPartId, String folderId) => _send(
        () => _httpClient.delete(_uri('/document/parts/$ownerPartId/tree-folders/$folderId'), headers: _headers),
        (_) {},
      );

  /// D5 (#16, spec section 16): `POST /parts/{root}/occurrence-moves?dry_run=` - a reorder in the level, or a move into another assembly
  /// level keeping the component's place in the world and carrying its mates. [rootPartId] is always the document's root Part (also under
  /// Make Focus and Edit Alone); [from] and [toParent] are paths from it. A refusal (422 with a `detail.type`) throws
  /// [OccurrenceMoveRefused]; any other failure an [ApiException].
  Future<OccurrenceMoveAnswer> moveOccurrence(
    String rootPartId, {
    required List<String> from,
    required List<String> toParent,
    String? before,
    String? folderId,
    bool dryRun = false,
  }) =>
      _sendMove(
        () => _httpClient.post(
              _uri('/document/parts/$rootPartId/occurrence-moves').replace(queryParameters: {'dry_run': dryRun ? 'true' : 'false'}),
              headers: _headers,
              body: jsonEncode({'from': from, 'to_parent': toParent, 'before': before, 'folder_id': folderId}),
            ),
        (body) => OccurrenceMoveAnswer.fromJson(body as Map<String, dynamic>),
      );

  /// D5: `POST /parts/{root}/occurrence-moves/undo` with a move answer's `undo`, exactly as it was received (spec 16: never rebuilt).
  /// A 409 (`stale_undo`: a Part changed since) or a refusal throws [OccurrenceMoveRefused].
  Future<void> undoOccurrenceMove(String rootPartId, Object undo) => _sendMove(
        () => _httpClient.post(
              _uri('/document/parts/$rootPartId/occurrence-moves/undo'),
              headers: _headers,
              body: jsonEncode(undo),
            ),
        (_) {},
      );

  /// [_send] for the move calls: a 409 or 422 whose `detail` has a `type` becomes an [OccurrenceMoveRefused] naming it.
  Future<T> _sendMove<T>(Future<http.Response> Function() request, T Function(dynamic decodedBody) onSuccess) async {
    http.Response response;
    try {
      response = await request().timeout(ApiConfig.documentRequestTimeout);
    } on Exception catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (response.statusCode == 409 || response.statusCode == 422) {
      String? type;
      try {
        final detail = (jsonDecode(response.body) as Map<String, dynamic>)['detail'];
        if (detail is Map<String, dynamic>) type = detail['type'] as String?;
      } catch (_) {}
      if (type != null) throw OccurrenceMoveRefused(type, statusCode: response.statusCode);
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException('Server returned ${response.statusCode}: ${_detailOf(response)}', statusCode: response.statusCode);
    }
    return decodeOrUnreadable(response.body, onSuccess, name: 'DocumentApiClient', statusCode: response.statusCode);
  }

  /// Assembly support: `GET /document/parts/{part_id}/mates` - the
  /// Assembly tree's own Mates list for [partId], full detail (unlike
  /// [PartDto.mateIds], ids only).
  Future<List<MateDto>> listMates(String partId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId/mates'), headers: _headers),
        (body) => (body as List).map((m) => MateDto.fromJson(m as Map<String, dynamic>)).toList(),
      );

  /// Phase 6 (`docs/assembly-scope.md` §3): `POST /document/parts/
  /// {part_id}/mates` - creates a Mate, data only (no solving as a side
  /// effect - `solveForOccurrence` below is the caller's own explicit next
  /// step). [references] must have exactly 2 entries (the backend's own
  /// `_validate_mate_create` rejects anything else with a 422).
  Future<MateDto> createMate(
    String partId, {
    required String type,
    required List<MateEntityRefDto> references,
    double? value,
    bool flipped = false,
    // Test report item 4: only meaningful for `type == 'concentric'`, but
    // always sent (mirrors `MateCreate.allow_rotation`'s own always-present,
    // default-`true` wire shape) rather than gated on `type` here - the
    // backend already ignores it for every other type.
    bool allowRotation = true,
    // `solve` (`group` | `minimal` | `auto`) makes the create atomic: the mate is stored together with the solved poses only if
    // the solve converges (422 and nothing stored otherwise). [solveOccurrenceId] names the occurrence it drives.
    String? solve,
    String? solveOccurrenceId,
    // The branch the mate stands for ([MateDto.alignment] / [MateDto.secondaryFlip]); sent only when given, so a mate that
    // carries only the deprecated [flipped] still has it read into them and anything else is Closest (resolved by the solve).
    String? alignment,
    bool? secondaryFlip,
    // Sends the branch fields as explicit nulls when [alignment]/[secondaryFlip] are not given: Closest to the pose the
    // solve starts from, instead of reading the deprecated [flipped] (false = anti-aligned) into them. For a mate made
    // on parts already where they belong (AI Modelling's mates turn), so it holds them there.
    bool closestBranch = false,
    // Earlier mates the user confirmed moving to their other branch (the preview's `branchChanges`); without them a mate
    // that needs them is refused with 422 `branch_change_needed`.
    List<BranchChangeDto> branchChanges = const [],
    // A limit mate's range (`limit_distance` / `limit_angle`); either bound may be left out.
    double? limitMin,
    double? limitMax,
    // M4: where each pick landed, local to its occurrence (mm, references order, null for a side without one), and the view
    // direction at the pick (world). Sent only when given; the backend accepts them and does not use them yet.
    List<List<double>?>? pickPoints,
    List<double>? viewDirection,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/mates').replace(
                queryParameters: solve == null
                    ? null
                    : {'solve': solve, if (solveOccurrenceId != null) 'occurrence_id': solveOccurrenceId},
              ),
              headers: _headers,
              body: jsonEncode({
                'type': type,
                'references': references.map((r) => r.toJson()).toList(),
                if (value != null) 'value': value,
                'flipped': flipped,
                'allow_rotation': allowRotation,
                if (alignment != null || closestBranch) 'alignment': alignment,
                if (secondaryFlip != null || closestBranch) 'secondary_flip': secondaryFlip,
                if (branchChanges.isNotEmpty) 'branch_changes': [for (final c in branchChanges) c.toJson()],
                if (limitMin != null) 'limit_min': limitMin,
                if (limitMax != null) 'limit_max': limitMax,
                if (pickPoints != null) 'pick_points': pickPoints,
                if (viewDirection != null) 'view_direction': viewDirection,
              }),
            ),
        (body) => MateDto.fromJson(body as Map<String, dynamic>),
      );

  /// Mate to origin (`docs/origin-scope.md` section 8, owner decision D1): `POST /document/parts/{part_id}/occurrences/{occurrence_id}/
  /// mate-to-origin` makes three coincident mates between the occurrence's Origin planes (XY, XZ, YZ) and the assembly's, solves them as
  /// one group and stores them with the solved poses, or nothing (422: `occurrence_is_fixed` for a grounded component,
  /// `mate_solve_did_not_converge` when its other mates forbid it). Answers the three mates. Needs `origin.mates` in `/health`.
  Future<List<MateDto>> mateToOrigin(String partId, String occurrenceId) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/occurrences/$occurrenceId/mate-to-origin'),
              headers: _headers,
            ),
        (body) => [for (final m in body as List) MateDto.fromJson(m as Map<String, dynamic>)],
      );

  /// `PATCH /document/parts/{part_id}/mates/{mate_id}` - `value`/`flipped`/
  /// `suppressed`/`allowRotation` only, mirroring [MateUpdate]'s own narrow
  /// mutation surface server-side (never `type`/`references` - a new Mate,
  /// not an edit of this one). Omitted (`null`) means "leave this field as
  /// it currently is" - same optional-vs-omitted convention every other
  /// partial-update call in this file already uses.
  Future<MateDto> updateMate(
    String partId,
    String mateId, {
    double? value,
    bool? flipped,
    bool? suppressed,
    bool? allowRotation,
    // As [createMate]: `solve` re-solves [solveOccurrenceId] and stores the edit with the poses, or keeps the old values (422).
    String? solve,
    String? solveOccurrenceId,
    List<BranchChangeDto> branchChanges = const [],
    // Setting either makes the branch the user's own (`branch_source: user`); leave both `null` to keep the stored branch.
    String? alignment,
    bool? secondaryFlip,
    // A limit mate's range: with [setLimitRange] both bounds are sent as they are (a null removes that bound).
    bool setLimitRange = false,
    double? limitMin,
    double? limitMax,
    // N1d: accept the face a held mate is bound to (`confirm_references`); with [solve] the mate is solved in the same call.
    bool confirmReferences = false,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/mates/$mateId').replace(
                queryParameters: solve == null
                    ? null
                    : {'solve': solve, if (solveOccurrenceId != null) 'occurrence_id': solveOccurrenceId},
              ),
              headers: _headers,
              body: jsonEncode({
                if (value != null) 'value': value,
                if (flipped != null) 'flipped': flipped,
                if (suppressed != null) 'suppressed': suppressed,
                if (allowRotation != null) 'allow_rotation': allowRotation,
                if (alignment != null) 'alignment': alignment,
                if (secondaryFlip != null) 'secondary_flip': secondaryFlip,
                if (branchChanges.isNotEmpty) 'branch_changes': [for (final c in branchChanges) c.toJson()],
                if (setLimitRange) 'limit_min': limitMin,
                if (setLimitRange) 'limit_max': limitMax,
                if (confirmReferences) 'confirm_references': true,
              }),
            ),
        (body) => MateDto.fromJson(body as Map<String, dynamic>),
      );

  /// `DELETE /document/parts/{part_id}/mates/{mate_id}` - 204, no body.
  Future<void> deleteMate(String partId, String mateId) => _send(
        () => _httpClient.delete(_uri('/document/parts/$partId/mates/$mateId'), headers: _headers),
        (_) {},
      );

  /// Phase 6 (`docs/assembly-scope.md` §3): `POST /document/parts/
  /// {part_id}/occurrences/{occurrence_id}/solve` - solves every Mate
  /// referencing [occurrenceId] against its fixed peers
  /// (`app.document.assembly_solver.solve_occurrence`) and, on success,
  /// returns the Occurrence with its newly-solved [OccurrenceDto.transform]
  /// already applied server-side. Called right after [createMate] for the
  /// newly-mated Occurrence (so it visibly snaps into place), and after a
  /// gizmo drag-end's own [updateOccurrenceTransform] call whenever that
  /// Occurrence has any Mates at all (the "clamped by mates" behavior from
  /// the original brief) - see the endpoint's own docstring for why this is
  /// a separate, explicit call rather than folded into either of those.
  /// Throws [ApiException] (422, `{"type": "mate_solve_did_not_converge",
  /// ...}`) if the Mate(s) can't actually be satisfied - the Occurrence's
  /// own transform is left unchanged server-side in that case, never a
  /// garbage partial result.
  ///
  /// [movement] says how mated neighbours are treated: `'group'` (default) lets them follow as their mates allow,
  /// `'minimal'` moves only [occurrenceId] (422 if that cannot satisfy its mates), `'auto'` tries `'minimal'` first and
  /// falls back to `'group'`.
  Future<OccurrenceDto> solveForOccurrence(String partId, String occurrenceId, {String movement = 'group'}) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/occurrences/$occurrenceId/solve').replace(
                queryParameters: movement == 'group' ? null : {'movement': movement},
              ),
              headers: _headers,
            ),
        (body) => OccurrenceDto.fromJson(body as Map<String, dynamic>),
      );

  /// Test report item 3 (New Mate ghost preview): `POST /document/parts/
  /// {part_id}/occurrences/{occurrence_id}/preview-mate-solve` - a dry-run
  /// counterpart to [solveForOccurrence] for a Mate that doesn't exist yet
  /// (the one currently being authored in [MatePanel]). Never throws for an
  /// unconverged/in-progress payload - unlike [solveForOccurrence], `false`
  /// is an entirely expected, frequent response here (see the endpoint's
  /// own docstring), so this returns [MateSolvePreviewDto.converged]`==
  /// false, transform: null` rather than an [ApiException] for that case;
  /// only a genuinely malformed request still throws.
  Future<MateSolvePreviewDto> previewMateSolve(
    String partId,
    String occurrenceId, {
    required String type,
    required List<MateEntityRefDto> references,
    double? value,
    bool flipped = false,
    bool allowRotation = true,
    String movement = 'group',
    // Previews an EDIT of this stored mate: it is left out of the solve and the given values stand in for it.
    String? replaceMateId,
    // The branch to preview (`null` = Closest: the solve resolves it, and the answer's `resolved` says which).
    String? alignment,
    bool? secondaryFlip,
    double? limitMin,
    double? limitMax,
    // M4: as [createMate]'s. [type] may also be `auto` (the backend picks the type from the picks and answers with
    // [MateSolvePreviewDto.suggestedType]) or `peg_in_hole`.
    List<List<double>?>? pickPoints,
    List<double>? viewDirection,
    // M4.1: a Distance with no [value]: preview it at the distance the picks are apart now ([MateSolvePreviewDto.measuredValue]).
    bool measureValue = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/occurrences/$occurrenceId/preview-mate-solve').replace(
                queryParameters: movement == 'group' && replaceMateId == null
                    ? null
                    : {
                        if (movement != 'group') 'movement': movement,
                        if (replaceMateId != null) 'replace_mate_id': replaceMateId,
                      },
              ),
              headers: _headers,
              body: jsonEncode({
                'type': type,
                'references': references.map((r) => r.toJson()).toList(),
                if (value != null) 'value': value,
                'flipped': flipped,
                'allow_rotation': allowRotation,
                if (alignment != null) 'alignment': alignment,
                if (secondaryFlip != null) 'secondary_flip': secondaryFlip,
                if (limitMin != null) 'limit_min': limitMin,
                if (limitMax != null) 'limit_max': limitMax,
                if (pickPoints != null) 'pick_points': pickPoints,
                if (viewDirection != null) 'view_direction': viewDirection,
                if (measureValue) 'measure_value': true,
              }),
            ),
        (body) => MateSolvePreviewDto.fromJson(body as Map<String, dynamic>),
      );

  /// `POST /document/parts/{part_id}/occurrences/{occurrence_id}/mate-motion`
  /// (`docs/constrained-drag-implementation-plan.md` §3): solves the GROUPED
  /// motion of [occurrenceId] (the grabbed occurrence) and its mated followers
  /// and returns the pose/basis anchor the free-motion projector runs on.
  /// [transform] is the wanted pose of the grabbed occurrence (`null` = its
  /// stored pose); [leverArm] in mm (`null` = the backend's bounding radius);
  /// [commit] `true` also persists every moved member atomically, release only.
  /// A non-converged answer is a normal 200 with `converged: false` (no
  /// basis) - NOT an exception; a fixed grabbed occurrence is a 422.
  Future<MateMotionDto> mateMotion(
    String partId,
    String occurrenceId, {
    RigidTransformDto? transform,
    double? leverArm,
    bool commit = false,
    List<MateMotionMemberDto>? reference,
    bool includeConstraintModel = true,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/occurrences/$occurrenceId/mate-motion'),
              headers: _headers,
              body: jsonEncode(
                MateMotionRequestDto(
                  transform: transform,
                  leverArm: leverArm,
                  commit: commit,
                  reference: reference,
                  includeConstraintModel: includeConstraintModel,
                ).toJson(),
              ),
            ),
        (body) => MateMotionDto.fromJson(body as Map<String, dynamic>),
      );

  /// Phase 7 (`docs/assembly-scope.md` §3 item 7): `GET /document/parts/
  /// {part_id}/component-patterns` - the Assembly tree's own Component
  /// Patterns list for [partId], full detail (unlike
  /// [PartDto.componentPatternIds], ids only).
  Future<List<ComponentPatternDto>> listComponentPatterns(String partId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId/component-patterns'), headers: _headers),
        (body) =>
            (body as List).map((p) => ComponentPatternDto.fromJson(p as Map<String, dynamic>)).toList(),
      );

  // --- The Appearance tool (`docs/appearance-tool-scope.md`) and scenes (`docs/scenes-scope.md`) ---------------------
  // Plain JSON maps: `lib/appearance/` works on the reference's JSON shapes (`appearance_rule.dart`), so these hand the
  // backend's bodies straight through rather than through DTOs.

  /// `GET /document/parts/{part_id}` as JSON: what the appearance model reads from it (`appearance`, `body_appearances`,
  /// `face_appearances` with each face's `current_index`, and `name`).
  Future<Map<String, dynamic>> getPartJson(String partId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId'), headers: _headers),
        (body) => body as Map<String, dynamic>,
      );

  /// `GET /document/parts/{part_id}/appearance-overrides`: the Part's override list (`legacy`, `unresolved` and
  /// `face_current_index` on each).
  Future<List<Map<String, dynamic>>> getAppearanceOverrides(String partId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId/appearance-overrides'), headers: _headers),
        (body) => [for (final o in (body as Map<String, dynamic>)['overrides'] as List) o as Map<String, dynamic>],
      );

  /// `PUT /document/parts/{part_id}/appearance-overrides`: sets or replaces the override with [record]'s target
  /// (`{path, scope?, pattern_id?, part_id?, body_id?, face?}`); `appearance: null` clears it. Returns the whole list.
  Future<List<Map<String, dynamic>>> putAppearanceOverride(String partId, Map<String, dynamic> record) => _send(
        () => _httpClient.put(
              _uri('/document/parts/$partId/appearance-overrides'),
              headers: _headers,
              body: jsonEncode(record),
            ),
        (body) => [for (final o in (body as Map<String, dynamic>)['overrides'] as List) o as Map<String, dynamic>],
      );

  /// `GET /document/parts/{part_id}/scenes`: the Part's scenes, each with `unresolved`.
  Future<List<Map<String, dynamic>>> listScenes(String partId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId/scenes'), headers: _headers),
        (body) => [for (final s in body as List) s as Map<String, dynamic>],
      );

  /// `POST /document/parts/{part_id}/scenes` (`{name, overrides, section_planes?, viewpoint?}`): the new scene.
  Future<Map<String, dynamic>> createScene(String partId, Map<String, dynamic> scene) => _send(
        () => _httpClient.post(_uri('/document/parts/$partId/scenes'), headers: _headers, body: jsonEncode(scene)),
        (body) => body as Map<String, dynamic>,
      );

  /// `PATCH /document/parts/{part_id}/scenes/{scene_id}`: each field given replaces that part of the scene whole.
  Future<Map<String, dynamic>> updateScene(String partId, String sceneId, Map<String, dynamic> fields) => _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/scenes/$sceneId'),
              headers: _headers,
              body: jsonEncode(fields),
            ),
        (body) => body as Map<String, dynamic>,
      );

  Future<void> deleteScene(String partId, String sceneId) => _send(
        () => _httpClient.delete(_uri('/document/parts/$partId/scenes/$sceneId'), headers: _headers),
        (_) {},
      );

  /// Phase 7: `POST /document/parts/{part_id}/component-patterns` - creates
  /// a `ComponentPattern` repeating every top-level Occurrence named in
  /// [sourceOccurrenceIds], data only (no derived instance is persisted -
  /// expansion happens at [getAssemblyMesh] fetch time). Linear fields
  /// ([direction]/[count]/[spacing]/[reverse]) are only meaningful when
  /// [patternType] is `'linear'`; circular fields ([axis]/[countAngular]/
  /// [angleTotal]/[reverseAngular]) only when it's `'circular'` - mirrors
  /// the backend's own per-`pattern_type` validation split.
  Future<ComponentPatternDto> createComponentPattern(
    String partId, {
    required List<String> sourceOccurrenceIds,
    required String patternType,
    List<double> direction = const [1.0, 0.0, 0.0],
    int count = 1,
    double spacing = 0.0,
    bool reverse = false,
    // Bug report (assembly testing): the optional second direction - see
    // [ComponentPatternDto]'s own doc comment on these four fields.
    List<double> direction2 = const [0.0, 1.0, 0.0],
    int count2 = 1,
    double spacing2 = 0.0,
    bool reverse2 = false,
    ComponentPatternAxisDto? axis,
    int countAngular = 1,
    double angleTotal = 360.0,
    bool reverseAngular = false,
    // Phase 14 (`docs/assembly-scope.md` §6 `[1] partial`): plumbed through
    // for `PlanTranslator`'s own `pattern_component` step execution - Phase
    // 11 added these to `ComponentPatternDto`'s own round-trip fidelity but
    // never exposed them on this create call, since nothing needed to send
    // a non-default value yet.
    List<int> skipIndices = const [],
    bool orientWithRotation = true,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/component-patterns'),
              headers: _headers,
              body: jsonEncode({
                'source_occurrence_ids': sourceOccurrenceIds,
                'pattern_type': patternType,
                'direction': direction,
                'count': count,
                'spacing': spacing,
                'reverse': reverse,
                'direction_2': direction2,
                'count_2': count2,
                'spacing_2': spacing2,
                'reverse_2': reverse2,
                if (axis != null) 'axis': axis.toJson(),
                'count_angular': countAngular,
                'angle_total': angleTotal,
                'reverse_angular': reverseAngular,
                'skip_indices': skipIndices,
                'orient_with_rotation': orientWithRotation,
              }),
            ),
        (body) => ComponentPatternDto.fromJson(body as Map<String, dynamic>),
      );

  /// `PATCH /document/parts/{part_id}/component-patterns/{pattern_id}` -
  /// partial update, omitted (`null`) fields left unchanged, mirroring
  /// [updateMate]'s own convention. `patternType` is never revised (a new
  /// pattern, not an edit of this one - see the backend's own
  /// `ComponentPatternUpdate` docstring).
  Future<ComponentPatternDto> updateComponentPattern(
    String partId,
    String patternId, {
    List<String>? sourceOccurrenceIds,
    List<double>? direction,
    int? count,
    double? spacing,
    bool? reverse,
    // Bug report (assembly testing): the optional second direction - see
    // [ComponentPatternDto]'s own doc comment on these four fields.
    List<double>? direction2,
    int? count2,
    double? spacing2,
    bool? reverse2,
    ComponentPatternAxisDto? axis,
    int? countAngular,
    double? angleTotal,
    bool? reverseAngular,
    bool? suppressed,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/component-patterns/$patternId'),
              headers: _headers,
              body: jsonEncode({
                if (sourceOccurrenceIds != null) 'source_occurrence_ids': sourceOccurrenceIds,
                if (direction != null) 'direction': direction,
                if (count != null) 'count': count,
                if (spacing != null) 'spacing': spacing,
                if (reverse != null) 'reverse': reverse,
                if (direction2 != null) 'direction_2': direction2,
                if (count2 != null) 'count_2': count2,
                if (spacing2 != null) 'spacing_2': spacing2,
                if (reverse2 != null) 'reverse_2': reverse2,
                if (axis != null) 'axis': axis.toJson(),
                if (countAngular != null) 'count_angular': countAngular,
                if (angleTotal != null) 'angle_total': angleTotal,
                if (reverseAngular != null) 'reverse_angular': reverseAngular,
                if (suppressed != null) 'suppressed': suppressed,
              }),
            ),
        (body) => ComponentPatternDto.fromJson(body as Map<String, dynamic>),
      );

  /// `DELETE /document/parts/{part_id}/component-patterns/{pattern_id}` -
  /// 204, no body.
  Future<void> deleteComponentPattern(String partId, String patternId) => _send(
        () => _httpClient.delete(
              _uri('/document/parts/$partId/component-patterns/$patternId'),
              headers: _headers,
            ),
        (_) {},
      );

  /// `POST /document/parts/{part_id}/component-patterns/{pattern_id}/dissolve` - turns every live copy of the pattern into a real,
  /// floating occurrence at exactly the copy's pose, re-points everything that named a copy at it and deletes the pattern (422 for a
  /// suppressed pattern, 404 for an unknown one). The result lists the new occurrences and `renamed` (old copy segment -> new id).
  Future<DissolvedPatternDto> dissolveComponentPattern(String partId, String patternId) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/component-patterns/$patternId/dissolve'),
              headers: _headers,
            ),
        (body) => DissolvedPatternDto.fromJson(body as Map<String, dynamic>),
      );

  /// Sectioning Tool: `POST /document/parts/{part_id}/section-preview` - a
  /// live, accurate, properly-capped section (clip) of [bodyIds] against
  /// [planes] (multiple planes combine by intersection - see each plane's
  /// own `{"origin": [...], "normal": [...], "flipped": ...}` shape, built
  /// by `SectionPlane.toRequestJson`). Unlike [getPartMesh], this is never
  /// used for the *interactive/pickable* mesh - it's purely a rendering
  /// swap-in once a gizmo drag settles or an Offset/Flip/Add/Remove/Toggle
  /// commits (see `docs/live-preview-pattern.md`'s debounce shape, mirrored
  /// by `PartScreen._scheduleSectionPreview`), and never touches this app's
  /// Feature/Body model at all - a section is transient view state, not a
  /// modeling operation (see `section_plane.dart`'s own doc comment).
  ///
  /// [quality] mirrors [getPartMesh]'s own `meshQuality` (0..1, omitted for
  /// the backend's own default tessellation). Throws [ApiException] (422)
  /// for an empty [planes] list (`{"type": "no_section_planes"}`) or an
  /// unrecognized body id (`{"type": "unknown_body_id", "body_id": "..."}`)
  /// - both surfaced via [ApiException.message] the same way every other
  /// structured `{"type": ...}` domain error in this backend already is
  /// (see [_detailOf]).
  Future<List<SectionPreviewResultDto>> sectionPreview(
    String partId, {
    required List<SectionBodyTargetDto> targets,
    required List<Map<String, dynamic>> planes,
    double? quality,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/section-preview').replace(
                queryParameters: quality == null ? null : {'quality': quality.toString()},
              ),
              headers: _headers,
              body: jsonEncode({'targets': targets.map((t) => t.toJson()).toList(), 'planes': planes}),
            ),
        (body) => (body as List)
            .map((b) => SectionPreviewResultDto.fromJson(b as Map<String, dynamic>))
            .toList(),
      );

  /// Native Save: the in-memory Document as a plain JSON object - no cached
  /// mesh/geometry (see the backend's `app.document.native_format.
  /// export_native` docstring for the full "pure parametric tree"
  /// rationale). The caller is responsible for writing this to an actual
  /// file - client-owned files, this app has no project storage of its own.
  ///
  /// [partId] omitted (default): every Part currently in the session - a
  /// full snapshot. [partId] given: just that one Part's own data (its own
  /// features *and* its own occurrences/mates, both of which can coexist -
  /// see `docs/assembly-scope.md` decision #2), which is what saving one
  /// file in a multi-file assembly actually needs - never the resolved
  /// subtree an Occurrence's `externalRef` points at, since that lives in
  /// its own separate file. Throws [ApiException] (404) for an unknown
  /// [partId].
  Future<Map<String, dynamic>> exportNative({String? partId}) => _send(
        () => _httpClient.get(
              _uri('/document/export/native')
                  .replace(queryParameters: partId == null ? null : {'part_id': partId}),
              headers: _headers,
            ),
        (body) => body as Map<String, dynamic>,
      );

  /// B5: `GET /health`'s `api_features` (what this backend can do that an older one cannot; see `app/main.py`). An older backend
  /// answers without the key: an empty set. Null when `/health` could not be read at all, so nothing can be claimed about it.
  Future<Set<String>?> apiFeatures({Duration? timeout}) async {
    final server = ApiConfig.baseUrl;
    try {
      final response = await _httpClient.get(_uri('/health'), headers: _headers).timeout(timeout ?? ApiConfig.documentRequestTimeout);
      if (response.statusCode < 200 || response.statusCode >= 300) return null;
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) return null;
      final features = decoded['api_features'];
      final offered = features is List ? {for (final f in features) f.toString()} : <String>{};
      _offered = (server, offered);
      return offered;
    } on Object {
      return null;
    }
  }

  /// The last answer of [apiFeatures], and the server that gave it.
  (String, Set<String>)? _offered;

  /// Whether this server lists [feature], asking it only when it has not said yet. No answer is a no, and it is asked again next time.
  Future<bool> _serverOffers(String feature) async {
    final known = _offered;
    final offered = known != null && known.$1 == ApiConfig.baseUrl ? known.$2 : await apiFeatures(timeout: const Duration(seconds: 4));
    return offered?.contains(feature) ?? false;
  }

  /// Native Load: the inverse of [exportNative] - a full replace, not a
  /// merge (client-owned files, locked-in scope): whatever Document/Sketches
  /// were open on the backend before this call are discarded entirely in
  /// favor of exactly what [nativeFileContents] describes. Throws
  /// [ApiException] (422) for anything malformed - an unsupported
  /// schema_version, an unknown Feature/entity/constraint type, a missing
  /// required field.
  Future<NativeImportResultDto> importNative(Map<String, dynamic> nativeFileContents) {
    _partMeshes.clear(); // another document
    return _send(
      () => _httpClient.post(
        _uri('/document/import/native'),
        headers: _headers,
        body: jsonEncode(nativeFileContents),
      ),
      (body) => NativeImportResultDto.fromJson(body as Map<String, dynamic>),
    );
  }

  /// AI Modelling's render-back check (`docs/ai-modelling/14-render-back-
  /// check.md`): the Part as a 3rd angle line drawing (PNG), plus its
  /// overall size in mm (world X/Y/Z) from the `X-Bounding-Box` header.
  Future<PartDrawingDto> getPartDrawing(String partId) async {
    final response = await _sendRaw(
      () => _httpClient.get(_uri('/document/parts/$partId/drawing.png'), headers: _headers),
    );
    final size = (response.headers['x-bounding-box'] ?? '')
        .split(',')
        .map((v) => double.tryParse(v.trim()))
        .whereType<double>()
        .toList();
    return PartDrawingDto(png: response.bodyBytes, boundingBoxSize: size.length == 3 ? size : null);
  }

  /// Export: raw file bytes for `format` (`'step'`/`'iges'`/`'stl'`/`'obj'`/`'glb'`)
  /// - the backend 400s if `partId` has no solid geometry yet (surfaced as
  /// an [ApiException] here, same as any other error response).
  Future<Uint8List> exportPart(String partId, String format) => _sendBytes(
        () => _httpClient.get(_uri('/document/parts/$partId/export/$format'), headers: _headers),
      );

  /// Assembly-audit gap `[29]` (`docs/assembly-scope.md`): [exportPart]'s
  /// own assembly-aware sibling - every placed Occurrence's real geometry
  /// (including `ComponentPattern`-derived instances), at its real composed
  /// world transform, not just `partId`'s own local Bodies. `PartScreen
  /// ._exportPart` picks this over [exportPart] only once `partId` actually
  /// has at least one Occurrence - a plain, non-assembly session keeps using
  /// [exportPart] unchanged (this endpoint is geometry-only, no MBD/
  /// material metadata, since a per-instance material mapping has no shape
  /// `export_step` supports yet - see that endpoint's own backend docstring).
  Future<Uint8List> exportAssemblyPart(String partId, String format) => _sendBytes(
        () => _httpClient.get(
              _uri('/document/parts/$partId/export/assembly-$format'),
              headers: _headers,
            ),
      );

  /// Import: brings [bytes] in as a fixed, non-parametric Body (locked-in
  /// scope - see the backend's `app.document.models.ImportFeature` own
  /// docstring). [sourceFormat] is `'step'`/`'iges'`/`'stl'`/`'obj'`/`'gltf'`, base64-
  /// encoded into the JSON body rather than a multipart upload (no other
  /// endpoint here uses multipart - this mirrors the native file format's
  /// own "binary data as a plain JSON string" convention instead). The
  /// backend 422s (`invalid_import_data`/`import_failed`, surfaced as an
  /// [ApiException] here) for a file it can't turn into usable geometry.
  Future<FeatureDto> createImportFeature(String partId, {
    required String sourceFormat,
    required Uint8List bytes,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/import-features'),
              headers: _headers,
              body: jsonEncode({
                'source_format': sourceFormat,
                'data_base64': base64Encode(bytes),
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// F-6: what a STEP / IGES file holds (parts, sub-assemblies, placements), read without importing it - so the import dialog can say "37 parts in 6
  /// sub-assemblies" and pick a default. 422s (`import_too_large`, `invalid_import_data`, ...) surface as an [ApiException].
  Future<ImportProbeDto> probeImport({required String sourceFormat, required Uint8List bytes}) => _send(
        () => _httpClient.post(
              _uri('/document/import/probe'),
              headers: _headers,
              body: jsonEncode({'source_format': sourceFormat, 'data_base64': base64Encode(bytes)}),
            ),
        (body) => ImportProbeDto.fromJson(body as Map<String, dynamic>),
      );

  /// F-6: imports a STEP file as an assembly (a Part per product, an Occurrence per placement) or an IGES file as one part per solid, adding it to
  /// [rootPartId] as a sub-assembly occurrence. The new Parts have no file yet: the result names the one suggested for each ([ImportAssemblyDto.suggestedFiles]).
  Future<ImportAssemblyDto> importAssembly(
    String rootPartId, {
    required String sourceFormat,
    required Uint8List bytes,
    String? name,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$rootPartId/import-assembly'),
              headers: _headers,
              body: jsonEncode({'source_format': sourceFormat, 'data_base64': base64Encode(bytes), if (name != null) 'name': name}),
            ),
        (body) => ImportAssemblyDto.fromJson(body as Map<String, dynamic>),
      );

  /// `docs/gear-design/08-entry-screen-and-preview.md`: the cheap
  /// `/gear/preview` endpoint - runs only `gear_math` server-side (no OCCT,
  /// no tessellation), cheap enough to call on every debounced keystroke
  /// while [GearDesignScreen]'s form is being edited. [gearKind] is
  /// `'external'`/`'internal'`/`'rack'` - the only two Feature types that
  /// exist yet (see that workstream's own scoped-down v1 note); a future
  /// gear type widens this to one more string value, not a new method.
  /// [outerDiameter] is required for `'internal'`, [backingHeight] optional
  /// for `'rack'` (omitted resolves to the backend's own default) - same
  /// rules [createGearFeature]/[createRackFeature] themselves enforce.
  /// [profileShift] (`'external'`/`'internal'` only) is optional too - null
  /// (the default) means "auto", matching `GearFeatureCreate.profile_
  /// shift`'s own convention, so a live preview matches what Create would
  /// actually produce - see [GearPreviewDto.effectiveProfileShift] for the
  /// live-computed value while auto.
  Future<GearPreviewDto> previewGear({
    required String gearKind,
    required double module,
    required int toothCount,
    double pressureAngleDegrees = 20.0,
    double? profileShift,
    double backlash = 0.0,
    double? outerDiameter,
    double? backingHeight,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/gear/preview'),
              headers: _headers,
              body: jsonEncode({
                'gear_kind': gearKind,
                'module': module,
                'tooth_count': toothCount,
                'pressure_angle_degrees': pressureAngleDegrees,
                if (profileShift != null) 'profile_shift': profileShift,
                'backlash': backlash,
                if (outerDiameter != null) 'outer_diameter': outerDiameter,
                if (backingHeight != null) 'backing_height': backingHeight,
              }),
            ),
        (body) => GearPreviewDto.fromJson(body as Map<String, dynamic>),
      );

  /// `docs/gear-design/02-gear-feature.md`: creates the real `GearFeature`
  /// (external or internal involute spur gear) once the user hits "Create"
  /// on [GearDesignScreen] - [planeRef] omitted defaults to the fixed XY
  /// plane at the backend, same as every other call site that leaves it
  /// unset. [outerDiameter] is required when [isInternal] is true,
  /// rejected otherwise (`_validate_gear_feature_payload`).
  ///
  /// `docs/gear-design/04-helical-herringbone-loft.md`: [helixAngleDegrees]
  /// (default `0.0`) and [herringbone] (default `false`) mirror
  /// `GearFeatureCreate`'s own identical fields - the defaults reproduce a
  /// plain spur gear byte-identically. Deliberately not threaded through
  /// [previewGear]: that workstream's own spike found a helical/herringbone
  /// tooth's flat 2D outline (what `/gear/preview` returns) is identical to
  /// the equivalent spur profile - the twist is a 3D-only effect gear_math's
  /// preview response has no way to represent and doesn't need to.
  ///
  /// On-device feedback (herringbone/complex-gear timeout investigation):
  /// [pointsPerFlank] (default `12`, matching the backend's own default)
  /// mirrors `GearFeatureCreate.points_per_flank` - [GearDesignScreen]'s
  /// draft-precision slider lowers it for a helical/herringbone gear, whose
  /// two twisted `ThruSections` lofts are the most expensive OCCT build
  /// this app can trigger from a single request.
  ///
  /// [profileShift] is optional - null (the default) means "auto", same
  /// `GearFeatureCreate.profile_shift` convention as [previewGear]'s own
  /// identical parameter.
  Future<FeatureDto> createGearFeature(
    String partId, {
    required String gearType,
    required bool isInternal,
    required double module,
    required int toothCount,
    required double faceWidth,
    double pressureAngleDegrees = 20.0,
    double? profileShift,
    double backlash = 0.0,
    double rootFilletRadius = 0.0,
    double? outerDiameter,
    PlaneRefDto? planeRef,
    List<String> targetBodyIds = const [],
    double helixAngleDegrees = 0.0,
    bool herringbone = false,
    int pointsPerFlank = 12,
    double boreDiameter = 0.0,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/gear-features'),
              headers: _headers,
              body: jsonEncode({
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
                'gear_type': gearType,
                'is_internal': isInternal,
                'module': module,
                'tooth_count': toothCount,
                'face_width': faceWidth,
                'pressure_angle_degrees': pressureAngleDegrees,
                if (profileShift != null) 'profile_shift': profileShift,
                'backlash': backlash,
                'root_fillet_radius': rootFilletRadius,
                if (outerDiameter != null) 'outer_diameter': outerDiameter,
                'target_body_ids': targetBodyIds,
                'helix_angle_degrees': helixAngleDegrees,
                'herringbone': herringbone,
                'points_per_flank': pointsPerFlank,
                if (boreDiameter > 0) 'bore_diameter': boreDiameter,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Gear-tree UX: partial update for an existing GearFeature, same
  /// omitted-keeps-current convention as [updateExtrudeFeature] - including
  /// when called with every optional argument omitted, which is a genuine
  /// no-op PATCH (`{}`) used purely to read back the Feature's current full
  /// state (every PATCH gear-family endpoint always returns the complete
  /// post-update Response, never just the changed fields). Returns the raw
  /// decoded response body rather than [FeatureDto] - a GearFeature carries
  /// far more type-specific data (module/toothCount/helix angle/...) than
  /// that shared DTO tracks, so [GearDesignScreen]'s own edit flow reads
  /// the fields it needs directly by key instead.
  Future<Map<String, dynamic>> updateGearFeature(
    String partId,
    String featureId, {
    PlaneRefDto? planeRef,
    String? gearType,
    bool? isInternal,
    double? module,
    int? toothCount,
    double? faceWidth,
    double? pressureAngleDegrees,
    double? profileShift,
    double? backlash,
    double? rootFilletRadius,
    double? outerDiameter,
    List<String>? targetBodyIds,
    double? helixAngleDegrees,
    bool? herringbone,
    int? pointsPerFlank,
    double? boreDiameter,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/gear-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
                if (gearType != null) 'gear_type': gearType,
                if (isInternal != null) 'is_internal': isInternal,
                if (module != null) 'module': module,
                if (toothCount != null) 'tooth_count': toothCount,
                if (faceWidth != null) 'face_width': faceWidth,
                if (pressureAngleDegrees != null) 'pressure_angle_degrees': pressureAngleDegrees,
                if (profileShift != null) 'profile_shift': profileShift,
                if (backlash != null) 'backlash': backlash,
                if (rootFilletRadius != null) 'root_fillet_radius': rootFilletRadius,
                if (outerDiameter != null) 'outer_diameter': outerDiameter,
                if (targetBodyIds != null) 'target_body_ids': targetBodyIds,
                if (helixAngleDegrees != null) 'helix_angle_degrees': helixAngleDegrees,
                if (herringbone != null) 'herringbone': herringbone,
                if (pointsPerFlank != null) 'points_per_flank': pointsPerFlank,
                if (boreDiameter != null) 'bore_diameter': boreDiameter,
              }),
            ),
        (body) => body as Map<String, dynamic>,
      );

  /// `docs/gear-design/03-rack.md`: creates the real `RackFeature` once the
  /// user hits "Create" on [GearDesignScreen] with `gearKind == 'rack'` -
  /// mirrors [createGearFeature]'s exact shape. [backingHeight] omitted
  /// resolves to `2 * module` at the backend.
  Future<FeatureDto> createRackFeature(
    String partId, {
    required String rackType,
    required double module,
    required int toothCount,
    required double faceWidth,
    double pressureAngleDegrees = 20.0,
    double backlash = 0.0,
    double? backingHeight,
    PlaneRefDto? planeRef,
    List<String> targetBodyIds = const [],
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/rack-features'),
              headers: _headers,
              body: jsonEncode({
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
                'rack_type': rackType,
                'module': module,
                'tooth_count': toothCount,
                'face_width': faceWidth,
                'pressure_angle_degrees': pressureAngleDegrees,
                'backlash': backlash,
                if (backingHeight != null) 'backing_height': backingHeight,
                'target_body_ids': targetBodyIds,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Gear-tree UX: partial update for an existing RackFeature - mirrors
  /// [updateGearFeature] exactly, including its no-op-PATCH-to-read-current-
  /// state usage.
  Future<Map<String, dynamic>> updateRackFeature(
    String partId,
    String featureId, {
    PlaneRefDto? planeRef,
    String? rackType,
    double? module,
    int? toothCount,
    double? faceWidth,
    double? pressureAngleDegrees,
    double? backlash,
    double? backingHeight,
    List<String>? targetBodyIds,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/rack-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
                if (rackType != null) 'rack_type': rackType,
                if (module != null) 'module': module,
                if (toothCount != null) 'tooth_count': toothCount,
                if (faceWidth != null) 'face_width': faceWidth,
                if (pressureAngleDegrees != null) 'pressure_angle_degrees': pressureAngleDegrees,
                if (backlash != null) 'backlash': backlash,
                if (backingHeight != null) 'backing_height': backingHeight,
                if (targetBodyIds != null) 'target_body_ids': targetBodyIds,
              }),
            ),
        (body) => body as Map<String, dynamic>,
      );

  /// `docs/gear-design/08-entry-screen-and-preview.md`'s "Chain/planetary/
  /// bevel-pair preview" extension - `/gear/preview` with `gear_kind:
  /// 'chain'`. [groups]/[stages] mirror `GearChainFeatureCreate`'s own
  /// shape minus `plane_ref` (the preview always draws in its own local
  /// frame, same convention [previewGear] already follows).
  Future<GearPreviewDto> previewGearChain({
    required List<GearGroupInputDto> groups,
    required List<GearChainStageInputDto> stages,
    double startDirectionDegrees = 0.0,
    double printClearanceMargin = 0.2,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/gear/preview'),
              headers: _headers,
              body: jsonEncode({
                'gear_kind': 'chain',
                'chain': {
                  'groups': groups.map((g) => g.toJson()).toList(),
                  'stages': stages.map((s) => s.toJson()).toList(),
                  'start_direction_degrees': startDirectionDegrees,
                  'print_clearance_margin': printClearanceMargin,
                },
              }),
            ),
        (body) => GearPreviewDto.fromJson(body as Map<String, dynamic>),
      );

  /// `/gear/preview` with `gear_kind: 'planetary'` - mirrors
  /// `PlanetaryGearFeatureCreate`'s own shape minus `plane_ref`.
  Future<GearPreviewDto> previewGearPlanetary({
    required double module,
    required int sunToothCount,
    required int ringToothCount,
    required int planetCount,
    required double faceWidth,
    required double ringOuterDiameter,
    double pressureAngleDegrees = 20.0,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/gear/preview'),
              headers: _headers,
              body: jsonEncode({
                'gear_kind': 'planetary',
                'planetary': {
                  'module': module,
                  'sun_tooth_count': sunToothCount,
                  'ring_tooth_count': ringToothCount,
                  'planet_count': planetCount,
                  'face_width': faceWidth,
                  'ring_outer_diameter': ringOuterDiameter,
                  'pressure_angle_degrees': pressureAngleDegrees,
                },
              }),
            ),
        (body) => GearPreviewDto.fromJson(body as Map<String, dynamic>),
      );

  /// `docs/gear-design/05-gear-chain-and-planetary.md`: creates the real
  /// `GearChainFeature` once the user hits "Create" on
  /// [GearChainDesignScreen] with chain mode selected - [planeRef] omitted
  /// defaults to the fixed XY plane at the backend, same as every other
  /// gear Feature create call.
  Future<FeatureDto> createGearChainFeature(
    String partId, {
    required List<GearGroupInputDto> groups,
    required List<GearChainStageInputDto> stages,
    double startDirectionDegrees = 0.0,
    double printClearanceMargin = 0.2,
    PlaneRefDto? planeRef,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/gear-chain-features'),
              headers: _headers,
              body: jsonEncode({
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
                'groups': groups.map((g) => g.toJson()).toList(),
                'stages': stages.map((s) => s.toJson()).toList(),
                'start_direction_degrees': startDirectionDegrees,
                'print_clearance_margin': printClearanceMargin,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Gear-tree UX: partial update for an existing GearChainFeature - mirrors
  /// [updateGearFeature]'s shape/no-op-PATCH usage, [groups]/[stages]
  /// substituting `GearChainFeatureCreate`'s own list fields for
  /// `GearFeatureCreate`'s flat ones.
  Future<Map<String, dynamic>> updateGearChainFeature(
    String partId,
    String featureId, {
    PlaneRefDto? planeRef,
    List<GearGroupInputDto>? groups,
    List<GearChainStageInputDto>? stages,
    double? startDirectionDegrees,
    double? printClearanceMargin,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/gear-chain-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
                if (groups != null) 'groups': groups.map((g) => g.toJson()).toList(),
                if (stages != null) 'stages': stages.map((s) => s.toJson()).toList(),
                if (startDirectionDegrees != null) 'start_direction_degrees': startDirectionDegrees,
                if (printClearanceMargin != null) 'print_clearance_margin': printClearanceMargin,
              }),
            ),
        (body) => body as Map<String, dynamic>,
      );

  /// `docs/gear-design/05-gear-chain-and-planetary.md`: creates the real
  /// `PlanetaryGearFeature` once the user hits "Create" on
  /// [GearChainDesignScreen] with planetary mode selected.
  Future<FeatureDto> createPlanetaryGearFeature(
    String partId, {
    required double module,
    required int sunToothCount,
    required int ringToothCount,
    required int planetCount,
    required double faceWidth,
    required double ringOuterDiameter,
    double pressureAngleDegrees = 20.0,
    PlaneRefDto? planeRef,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/planetary-gear-features'),
              headers: _headers,
              body: jsonEncode(planetaryGearFeatureJson(
                planeRef: planeRef,
                module: module,
                sunToothCount: sunToothCount,
                ringToothCount: ringToothCount,
                planetCount: planetCount,
                faceWidth: faceWidth,
                ringOuterDiameter: ringOuterDiameter,
                pressureAngleDegrees: pressureAngleDegrees,
              )),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// The exact wire payload [createPlanetaryGearFeature] above sends,
  /// factored out (LOD Phase 2 chunk 4) for the same reason
  /// [bevelPairFeatureJson] was - shared by [createPlanetaryGearFeatureJob]/
  /// [previewPlanetaryGearFeatureCoarse] and by a caller (e.g.
  /// [GearChainDesignScreen]'s own job-mode create path) that needs the same
  /// payload for more than one of those calls.
  static Map<String, dynamic> planetaryGearFeatureJson({
    PlaneRefDto? planeRef,
    required double module,
    required int sunToothCount,
    required int ringToothCount,
    required int planetCount,
    required double faceWidth,
    required double ringOuterDiameter,
    double pressureAngleDegrees = 20.0,
  }) =>
      {
        if (planeRef != null) 'plane_ref': planeRef.toJson(),
        'module': module,
        'sun_tooth_count': sunToothCount,
        'ring_tooth_count': ringToothCount,
        'planet_count': planetCount,
        'face_width': faceWidth,
        'ring_outer_diameter': ringOuterDiameter,
        'pressure_angle_degrees': pressureAngleDegrees,
      };

  /// LOD Phase 2 chunk 4: job-mode counterpart to [createPlanetaryGearFeature]
  /// - mirrors [createBevelPairFeatureJob]'s own shape exactly. [payload] is
  /// normally built via [planetaryGearFeatureJson].
  Future<JobCreateDto> createPlanetaryGearFeatureJob(String partId, Map<String, dynamic> payload) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/planetary-gear-features/jobs'),
              headers: _headers,
              body: jsonEncode(payload),
            ),
        (body) => JobCreateDto.fromJson(body as Map<String, dynamic>),
      );

  /// LOD Phase 2 chunk 4: the 3D coarse analogue of
  /// [createPlanetaryGearFeature] for a not-yet-created payload - mirrors
  /// [previewBevelPairFeatureCoarse]'s own shape. [payload] is the same
  /// [planetaryGearFeatureJson] map [createPlanetaryGearFeatureJob] was
  /// submitted with.
  Future<List<BodyMeshDto>> previewPlanetaryGearFeatureCoarse(String partId, Map<String, dynamic> payload) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/planetary-gear-features/coarse-preview'),
              headers: _headers,
              body: jsonEncode(payload),
            ),
        (body) => (body as List).map((b) => BodyMeshDto.fromJson(b as Map<String, dynamic>)).toList(),
      );

  /// LOD Phase 2 chunk 4 (`docs/lod-strategy/02-phase2-design.md` SS4):
  /// polls a job's current state - shared by every job-mode Feature type
  /// (`BevelPairFeature`, `PlanetaryGearFeature`), the same one route the
  /// backend itself uses for both (`app.document.router.get_job_status`).
  Future<JobStatusDto> getJobStatus(String partId, String jobId) => _send(
        () => _httpClient.get(_uri('/document/parts/$partId/jobs/$jobId'), headers: _headers),
        (body) => JobStatusDto.fromJson(body as Map<String, dynamic>),
      );

  /// Requests cancellation of an in-flight job - shared by every job-mode
  /// Feature type, same reasoning as [getJobStatus]. Throws [ApiException]
  /// (404: unknown job; 409: already reached a terminal state), matching
  /// `app.document.router.cancel_job_endpoint`.
  Future<JobCancelDto> cancelJob(String partId, String jobId) => _send(
        () => _httpClient.post(_uri('/document/parts/$partId/jobs/$jobId/cancel'), headers: _headers),
        (body) => JobCancelDto.fromJson(body as Map<String, dynamic>),
      );

  /// Gear-tree UX: partial update for an existing PlanetaryGearFeature -
  /// mirrors [updateGearFeature]'s shape/no-op-PATCH usage.
  Future<Map<String, dynamic>> updatePlanetaryGearFeature(
    String partId,
    String featureId, {
    PlaneRefDto? planeRef,
    double? module,
    int? sunToothCount,
    int? ringToothCount,
    int? planetCount,
    double? faceWidth,
    double? ringOuterDiameter,
    double? pressureAngleDegrees,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/planetary-gear-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
                if (module != null) 'module': module,
                if (sunToothCount != null) 'sun_tooth_count': sunToothCount,
                if (ringToothCount != null) 'ring_tooth_count': ringToothCount,
                if (planetCount != null) 'planet_count': planetCount,
                if (faceWidth != null) 'face_width': faceWidth,
                if (ringOuterDiameter != null) 'ring_outer_diameter': ringOuterDiameter,
                if (pressureAngleDegrees != null) 'pressure_angle_degrees': pressureAngleDegrees,
              }),
            ),
        (body) => body as Map<String, dynamic>,
      );

  /// `docs/gear-design/10-bevel-gear.md`: `/gear/preview` with `gear_kind:
  /// 'bevel_gear'` - mirrors `BevelGearFeatureCreate`'s own shape minus
  /// `plane_ref`/`bevel_type`/`target_body_ids`.
  Future<GearPreviewDto> previewGearBevelGear({
    required double module,
    required int toothCount,
    required double faceWidth,
    required double pitchConeAngleDegrees,
    double pressureAngleDegrees = 20.0,
    double backlash = 0.0,
    double profileShift = 0.0,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/gear/preview'),
              headers: _headers,
              body: jsonEncode({
                'gear_kind': 'bevel_gear',
                'bevel_gear': {
                  'module': module,
                  'tooth_count': toothCount,
                  'face_width': faceWidth,
                  'pitch_cone_angle_degrees': pitchConeAngleDegrees,
                  'pressure_angle_degrees': pressureAngleDegrees,
                  'backlash': backlash,
                  'profile_shift': profileShift,
                },
              }),
            ),
        (body) => GearPreviewDto.fromJson(body as Map<String, dynamic>),
      );

  /// `docs/gear-design/11-bevel-pair.md`: `/gear/preview` with `gear_kind:
  /// 'bevel_pair'` - mirrors `BevelPairFeatureCreate`'s own shape minus
  /// `plane_ref`. Cone angles are auto-derived server-side, not sent here.
  ///
  /// `docs/gear-design/13-spiral-bevel-pair.md`: [spiralAngleDegrees]/
  /// [spiralHand1]/[spiralHand2] are included purely so the live preview
  /// can surface a hand-of-spiral mismatch warning before Create - cheap,
  /// pure math server-side (no OCCT solid is built for a preview at all),
  /// unlike the real per-build phase search `createBevelPairFeature`'s own
  /// call runs.
  Future<GearPreviewDto> previewGearBevelPair({
    required double module,
    required int toothCount1,
    // null (the default) means "auto" - matches the backend's own
    // BevelPairMemberSpecSchema.profile_shift default, resolved server-
    // side (app.document.bevel_pair.resolve_member_profile_shifts) to
    // whichever value keeps this member's own tooth tip clear of the
    // other member's material, and surfaced back on the response's own
    // GearPreviewBevelMemberDto.effectiveProfileShift.
    double? profileShift1,
    required int toothCount2,
    double? profileShift2,
    required double faceWidth,
    double pressureAngleDegrees = 20.0,
    double shaftAngleDegrees = 90.0,
    double backlash = 0.0,
    double spiralAngleDegrees = 0.0,
    String spiralHand1 = 'right',
    String spiralHand2 = 'left',
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/gear/preview'),
              headers: _headers,
              body: jsonEncode({
                'gear_kind': 'bevel_pair',
                'bevel_pair': {
                  'module': module,
                  'member_1': {
                    'tooth_count': toothCount1,
                    'profile_shift': profileShift1,
                    'spiral_hand': spiralHand1,
                  },
                  'member_2': {
                    'tooth_count': toothCount2,
                    'profile_shift': profileShift2,
                    'spiral_hand': spiralHand2,
                  },
                  'face_width': faceWidth,
                  'pressure_angle_degrees': pressureAngleDegrees,
                  'shaft_angle_degrees': shaftAngleDegrees,
                  'backlash': backlash,
                  'spiral_angle_degrees': spiralAngleDegrees,
                },
              }),
            ),
        (body) => GearPreviewDto.fromJson(body as Map<String, dynamic>),
      );

  /// `docs/gear-design/10-bevel-gear.md`: creates the real `BevelGearFeature`
  /// once the user hits "Create" on [BevelDesignScreen] in single-gear mode.
  ///
  /// `docs/gear-design/12-spiral-bevel-gear.md`: [spiralAngleDegrees]
  /// (default `0.0`, a literal no-op producing the plain straight-bevel
  /// construction) and [spiralHand] (`'left'`/`'right'`, meaningless unless
  /// `spiralAngleDegrees != 0.0`) turn on the spiral variant.
  Future<FeatureDto> createBevelGearFeature(
    String partId, {
    required String bevelType,
    required double module,
    required int toothCount,
    required double faceWidth,
    required double pitchConeAngleDegrees,
    double pressureAngleDegrees = 20.0,
    double backlash = 0.0,
    double profileShift = 0.0,
    PlaneRefDto? planeRef,
    List<String> targetBodyIds = const [],
    int pointsPerFlank = 12,
    double spiralAngleDegrees = 0.0,
    String spiralHand = 'right',
    double boreDiameter = 0.0,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/bevel-gear-features'),
              headers: _headers,
              body: jsonEncode({
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
                'bevel_type': bevelType,
                'module': module,
                'tooth_count': toothCount,
                'face_width': faceWidth,
                'pitch_cone_angle_degrees': pitchConeAngleDegrees,
                'pressure_angle_degrees': pressureAngleDegrees,
                'backlash': backlash,
                'profile_shift': profileShift,
                'target_body_ids': targetBodyIds,
                'points_per_flank': pointsPerFlank,
                'spiral_angle_degrees': spiralAngleDegrees,
                'spiral_hand': spiralHand,
                if (boreDiameter > 0) 'bore_diameter': boreDiameter,
              }),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
      );

  /// Gear-tree UX: partial update for an existing BevelGearFeature - mirrors
  /// [updateGearFeature]'s shape/no-op-PATCH usage.
  Future<Map<String, dynamic>> updateBevelGearFeature(
    String partId,
    String featureId, {
    PlaneRefDto? planeRef,
    String? bevelType,
    double? module,
    int? toothCount,
    double? faceWidth,
    double? pitchConeAngleDegrees,
    double? pressureAngleDegrees,
    double? backlash,
    double? profileShift,
    List<String>? targetBodyIds,
    int? pointsPerFlank,
    double? spiralAngleDegrees,
    String? spiralHand,
    double? boreDiameter,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/bevel-gear-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
                if (bevelType != null) 'bevel_type': bevelType,
                if (module != null) 'module': module,
                if (toothCount != null) 'tooth_count': toothCount,
                if (faceWidth != null) 'face_width': faceWidth,
                if (pitchConeAngleDegrees != null) 'pitch_cone_angle_degrees': pitchConeAngleDegrees,
                if (pressureAngleDegrees != null) 'pressure_angle_degrees': pressureAngleDegrees,
                if (backlash != null) 'backlash': backlash,
                if (profileShift != null) 'profile_shift': profileShift,
                if (targetBodyIds != null) 'target_body_ids': targetBodyIds,
                if (pointsPerFlank != null) 'points_per_flank': pointsPerFlank,
                if (spiralAngleDegrees != null) 'spiral_angle_degrees': spiralAngleDegrees,
                if (spiralHand != null) 'spiral_hand': spiralHand,
                if (boreDiameter != null) 'bore_diameter': boreDiameter,
              }),
            ),
        (body) => body as Map<String, dynamic>,
      );

  /// `docs/gear-design/11-bevel-pair.md`: creates the real `BevelPairFeature`
  /// once the user hits "Create" on [BevelDesignScreen] in pair mode.
  ///
  /// `docs/gear-design/13-spiral-bevel-pair.md`: [spiralAngleDegrees]
  /// (default `0.0`, a literal no-op) is pair-level shared - both members
  /// physically mesh at one spiral trace, the same reasoning already
  /// applied to `module`/`pressureAngleDegrees`. [spiralHand1]/[spiralHand2]
  /// are per-member so a real hand-of-spiral *mismatch* is representable
  /// (`bevel_math.spiral_hand_mismatch_warning`) - defaulted here to
  /// opposite hands (`'right'`/`'left'`) so a freshly-created pair meshes
  /// correctly out of the box. Uses [ApiConfig.spiralBevelPairRequestTimeout]
  /// instead of the blanket [ApiConfig.documentRequestTimeout] whenever
  /// [spiralAngleDegrees] is non-zero - see that constant's own doc comment
  /// for why a spiral pair's own real per-build meshing-phase search needs
  /// categorically more headroom than every other `/document` call.
  Future<FeatureDto> createBevelPairFeature(
    String partId, {
    required double module,
    required int toothCount1,
    // null (the default) means "auto" - see [previewGearBevelPair]'s own
    // doc comment.
    double? profileShift1,
    required int toothCount2,
    double? profileShift2,
    required double faceWidth,
    double pressureAngleDegrees = 20.0,
    double shaftAngleDegrees = 90.0,
    double backlash = 0.0,
    PlaneRefDto? planeRef,
    int pointsPerFlank = 12,
    double spiralAngleDegrees = 0.0,
    String spiralHand1 = 'right',
    String spiralHand2 = 'left',
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/bevel-pair-features'),
              headers: _headers,
              body: jsonEncode(bevelPairFeatureJson(
                planeRef: planeRef,
                module: module,
                toothCount1: toothCount1,
                profileShift1: profileShift1,
                toothCount2: toothCount2,
                profileShift2: profileShift2,
                faceWidth: faceWidth,
                pressureAngleDegrees: pressureAngleDegrees,
                shaftAngleDegrees: shaftAngleDegrees,
                backlash: backlash,
                pointsPerFlank: pointsPerFlank,
                spiralAngleDegrees: spiralAngleDegrees,
                spiralHand1: spiralHand1,
                spiralHand2: spiralHand2,
              )),
            ),
        (body) => FeatureDto.fromJson(body as Map<String, dynamic>),
        timeout: spiralAngleDegrees != 0.0 ? ApiConfig.spiralBevelPairRequestTimeout : null,
      );

  /// The exact wire payload [createBevelPairFeature] above sends, factored
  /// out (LOD Phase 2 chunk 4) so [createBevelPairFeatureJob]/
  /// [previewBevelPairFeatureCoarse] - and a caller building a payload once
  /// to reuse across both, like [BevelDesignScreen]'s own job-mode create
  /// path - share one source of truth for the field names/shape instead of
  /// three independent copies.
  static Map<String, dynamic> bevelPairFeatureJson({
    PlaneRefDto? planeRef,
    required double module,
    required int toothCount1,
    double? profileShift1,
    required int toothCount2,
    double? profileShift2,
    required double faceWidth,
    double pressureAngleDegrees = 20.0,
    double shaftAngleDegrees = 90.0,
    double backlash = 0.0,
    int pointsPerFlank = 12,
    double spiralAngleDegrees = 0.0,
    String spiralHand1 = 'right',
    String spiralHand2 = 'left',
  }) =>
      {
        if (planeRef != null) 'plane_ref': planeRef.toJson(),
        'module': module,
        'member_1': {
          'tooth_count': toothCount1,
          'profile_shift': profileShift1,
          'spiral_hand': spiralHand1,
        },
        'member_2': {
          'tooth_count': toothCount2,
          'profile_shift': profileShift2,
          'spiral_hand': spiralHand2,
        },
        'face_width': faceWidth,
        'pressure_angle_degrees': pressureAngleDegrees,
        'shaft_angle_degrees': shaftAngleDegrees,
        'backlash': backlash,
        'points_per_flank': pointsPerFlank,
        'spiral_angle_degrees': spiralAngleDegrees,
      };

  /// LOD Phase 2 chunk 4 (`docs/lod-strategy/02-phase2-design.md` SS4):
  /// job-mode counterpart to [createBevelPairFeature] - same payload shape
  /// ([bevelPairFeatureJson]), but posts to the job-mode route and returns
  /// immediately with a [JobCreateDto] rather than waiting for the real
  /// build. [payload] is normally built via [bevelPairFeatureJson] and
  /// reused for [previewBevelPairFeatureCoarse] and [PendingJobStore]
  /// persistence, so all three describe the exact same not-yet-created
  /// Feature.
  Future<JobCreateDto> createBevelPairFeatureJob(String partId, Map<String, dynamic> payload) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/bevel-pair-features/jobs'),
              headers: _headers,
              body: jsonEncode(payload),
            ),
        (body) => JobCreateDto.fromJson(body as Map<String, dynamic>),
      );

  /// LOD Phase 2 chunk 4: the 3D coarse analogue of [createBevelPairFeature]
  /// for a not-yet-created payload - mirrors [previewPatternFeatureCoarse]'s
  /// own shape/never-persisted contract. [payload] is the same
  /// [bevelPairFeatureJson] map [createBevelPairFeatureJob] was submitted
  /// with.
  Future<List<BodyMeshDto>> previewBevelPairFeatureCoarse(String partId, Map<String, dynamic> payload) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/bevel-pair-features/coarse-preview'),
              headers: _headers,
              body: jsonEncode(payload),
            ),
        (body) => (body as List).map((b) => BodyMeshDto.fromJson(b as Map<String, dynamic>)).toList(),
      );

  /// Gear-tree UX: partial update for an existing BevelPairFeature - mirrors
  /// [updateGearFeature]'s shape/no-op-PATCH usage. `member_1`/`member_2`
  /// are only ever sent as a whole pair (matching the backend's
  /// `BevelPairMemberSpecSchema` - there's no way to update just one
  /// member's tooth count while leaving its profile shift or spiral hand
  /// alone at the wire level), so [toothCount1]/[toothCount2] gate whether
  /// each member is sent at all - a caller updating a pair always has its
  /// own full current form state for both fields anyway, the same way
  /// [createBevelPairFeature] is always called with every field populated.
  /// [spiralHand1]/[spiralHand2] ride along with [toothCount1]/[toothCount2]
  /// for the same reason [profileShift1]/[profileShift2] already do -
  /// omitting them while sending a tooth-count change would silently reset
  /// that member's own hand back to the schema's own `'right'` default.
  Future<Map<String, dynamic>> updateBevelPairFeature(
    String partId,
    String featureId, {
    PlaneRefDto? planeRef,
    double? module,
    int? toothCount1,
    // null (the default) means "auto" - see [previewGearBevelPair]'s own
    // doc comment. Note this is genuinely different from *omitting*
    // [toothCount1] (which leaves member_1 untouched entirely, profile
    // shift included) - passing [toothCount1] with this left null sends
    // member_1 with an explicit `"profile_shift": null`, resetting an
    // existing explicit override back to auto.
    double? profileShift1,
    String spiralHand1 = 'right',
    int? toothCount2,
    double? profileShift2,
    String spiralHand2 = 'left',
    double? faceWidth,
    double? pressureAngleDegrees,
    double? shaftAngleDegrees,
    double? backlash,
    int? pointsPerFlank,
    double? spiralAngleDegrees,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/document/parts/$partId/bevel-pair-features/$featureId'),
              headers: _headers,
              body: jsonEncode({
                if (planeRef != null) 'plane_ref': planeRef.toJson(),
                if (module != null) 'module': module,
                if (toothCount1 != null)
                  'member_1': {
                    'tooth_count': toothCount1,
                    'profile_shift': profileShift1,
                    'spiral_hand': spiralHand1,
                  },
                if (toothCount2 != null)
                  'member_2': {
                    'tooth_count': toothCount2,
                    'profile_shift': profileShift2,
                    'spiral_hand': spiralHand2,
                  },
                if (faceWidth != null) 'face_width': faceWidth,
                if (pressureAngleDegrees != null) 'pressure_angle_degrees': pressureAngleDegrees,
                if (shaftAngleDegrees != null) 'shaft_angle_degrees': shaftAngleDegrees,
                if (backlash != null) 'backlash': backlash,
                if (pointsPerFlank != null) 'points_per_flank': pointsPerFlank,
                if (spiralAngleDegrees != null) 'spiral_angle_degrees': spiralAngleDegrees,
              }),
            ),
        (body) => body as Map<String, dynamic>,
        timeout: (spiralAngleDegrees ?? 0.0) != 0.0 ? ApiConfig.spiralBevelPairRequestTimeout : null,
      );

  void close() => _httpClient.close();
}

List<double>? _doubleList(Object? value) => value is List ? [for (final v in value) (v as num).toDouble()] : null;


/// D5 (spec section 16): a move the backend refused (`detail.type`: `cycle`, `pattern_member`, `target_not_assembly`, `stale_undo`, ...).
/// [message] is what the screen says.
class OccurrenceMoveRefused extends ApiException {
  final String type;
  OccurrenceMoveRefused(this.type, {super.statusCode}) : super(occurrenceMoveRefusalText(type));
}

/// What the screen says for a move refusal of [type] (spec section 16's table).
String occurrenceMoveRefusalText(String type) => switch (type) {
      'cycle' => 'Cannot move a component into itself or into a copy of its own sub-assembly',
      'pattern_member' => 'A component in a pattern cannot be moved',
      'target_not_assembly' => 'Only an assembly can hold components',
      'occurrence_not_found' => 'The component or the target is no longer there',
      'before_not_in_target' => 'The place to drop at is no longer in that level',
      'folder_not_found' => 'That folder is no longer there',
      'not_root' => "The move must name the document's root",
      'stale_undo' => 'Cannot undo the move: the assembly has changed since',
      'invalid_undo' => 'Cannot undo the move: its record could not be read',
      _ => 'The move was refused ($type)',
    };

/// A moved mate's old and new place (spec section 16, `mates_moved`).
class MovedMateDto {
  final String oldPartId;
  final String oldId;
  final String newPartId;
  final String newId;
  const MovedMateDto({required this.oldPartId, required this.oldId, required this.newPartId, required this.newId});
  factory MovedMateDto.fromJson(Map<String, dynamic> j) => MovedMateDto(
        oldPartId: j['old_part_id'] as String,
        oldId: j['old_id'] as String,
        newPartId: j['new_part_id'] as String,
        newId: j['new_id'] as String,
      );
}

/// The answer of `POST /parts/{root}/occurrence-moves` (spec section 16). [undo] is kept as the decoded JSON, untouched, to send back.
class OccurrenceMoveAnswer {
  final bool dryRun;

  /// `reorder`, `restructure` or `none`.
  final String kind;
  final bool changed;
  final String occurrenceId;

  /// The moved occurrence's new path from the document's root.
  final List<String> path;
  final String? oldParentPartId;
  final String? targetPartId;
  final int oldParentPlacements;
  final int targetPlacements;
  final int matesRewritten;
  final List<MovedMateDto> matesMoved;

  /// The dropped mates in full (as `GET .../mates` lists them) and the Part each was on.
  final List<({String partId, MateDto mate})> matesDropped;
  final int appearanceOverridesDropped;
  final int sceneOverridesDropped;
  final List<String> changedPartIds;
  final Object? undo;

  const OccurrenceMoveAnswer({
    required this.dryRun,
    required this.kind,
    required this.changed,
    required this.occurrenceId,
    required this.path,
    this.oldParentPartId,
    this.targetPartId,
    this.oldParentPlacements = 1,
    this.targetPlacements = 1,
    this.matesRewritten = 0,
    this.matesMoved = const [],
    this.matesDropped = const [],
    this.appearanceOverridesDropped = 0,
    this.sceneOverridesDropped = 0,
    this.changedPartIds = const [],
    this.undo,
  });

  static int _count(Object? v) => v is List ? v.length : (v is num ? v.toInt() : 0);

  factory OccurrenceMoveAnswer.fromJson(Map<String, dynamic> j) => OccurrenceMoveAnswer(
        dryRun: j['dry_run'] as bool? ?? false,
        kind: j['kind'] as String? ?? 'none',
        changed: j['changed'] as bool? ?? false,
        occurrenceId: j['occurrence_id'] as String,
        path: [for (final p in j['path'] as List? ?? const []) p as String],
        oldParentPartId: j['old_parent_part_id'] as String?,
        targetPartId: j['target_part_id'] as String?,
        oldParentPlacements: (j['old_parent_placements'] as num?)?.toInt() ?? 1,
        targetPlacements: (j['target_placements'] as num?)?.toInt() ?? 1,
        matesRewritten: _count(j['mates_rewritten']),
        matesMoved: [for (final m in j['mates_moved'] as List? ?? const []) MovedMateDto.fromJson(m as Map<String, dynamic>)],
        matesDropped: [
          for (final m in j['mates_dropped'] as List? ?? const [])
            (partId: (m as Map<String, dynamic>)['part_id'] as String, mate: MateDto.fromJson(m['mate'] as Map<String, dynamic>)),
        ],
        appearanceOverridesDropped: _count(j['appearance_overrides_dropped']),
        sceneOverridesDropped: _count(j['scene_overrides_dropped']),
        changedPartIds: [for (final p in j['changed_part_ids'] as List? ?? const []) p as String],
        undo: j['undo'],
      );
}


/// D6 (#17; spec section 13, "A feature made while rolled back"): adds `insert_before=<feature id>` to the requests that make a feature in a
/// Part's history (`POST /document/parts/{id}/...-features`, `.../features/sketch`, their `coarse-preview` and `ai-plan/validate`) and to the
/// single `DELETE .../features/{id}` (a preview made and deleted again), so a feature made while the Part is rolled back goes in at the bar.
/// Everything else passes as it is: other POSTs ignore the parameter, the two gear job routes refuse it (the screen rolls forward first), and
/// the cascade delete reads the whole history.
class InsertBeforeClient extends http.BaseClient {
  InsertBeforeClient(this._inner);

  final http.Client _inner;

  /// The id of the feature to insert before in a Part, or null (append).
  String? Function(String partId)? provider;

  // Not anchored at the start: the server URL the user configured may have a path of its own (`https://host/cad` puts `/cad` before it).
  static final RegExp _partPath = RegExp(r'/document/parts/([^/]+)/(.+)$');

  /// Whether a request to [path] with [method] may carry the parameter (the provider is asked only for these).
  static bool takesInsertBefore(String method, String path) {
    final m = _partPath.firstMatch(path);
    if (m == null) return false;
    final rest = m.group(2)!;
    if (method == 'DELETE') return RegExp(r'^features/[^/]+$').hasMatch(rest);
    if (method != 'POST') return false;
    if (rest.endsWith('/jobs')) return false;
    // Only the routes that make a feature: `<kind>-features`, `features/sketch`, a coarse preview, the AI plan's validate call.
    return RegExp(r'^[a-z0-9-]+-features$').hasMatch(rest) ||
        rest == 'features/sketch' ||
        rest.endsWith('coarse-preview') ||
        rest == 'ai-plan/validate';
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final provider = this.provider;
    if (provider != null && request is http.Request && !request.url.queryParameters.containsKey('insert_before')) {
      final m = _partPath.firstMatch(request.url.path);
      if (m != null && takesInsertBefore(request.method, request.url.path)) {
        final id = provider(m.group(1)!);
        if (id != null && id.isNotEmpty) {
          final copy = http.Request(request.method, request.url.replace(queryParameters: {...request.url.queryParameters, 'insert_before': id}))
            ..headers.addAll(request.headers)
            ..bodyBytes = request.bodyBytes
            ..followRedirects = request.followRedirects
            ..maxRedirects = request.maxRedirects
            ..persistentConnection = request.persistentConnection;
          return _inner.send(copy);
        }
      }
    }
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}
