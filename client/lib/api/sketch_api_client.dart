import 'dart:convert';
import 'dart:developer' as developer;

import 'package:http/http.dart' as http;

import '../config.dart';
import 'dimension_label_placement.dart';

/// Raised for any backend call that fails - unreachable host, timeout, or a
/// non-2xx response - so callers can show one consistent error message
/// rather than handling each failure mode separately.
///
/// [statusCode] is the HTTP status when the server actually responded (null
/// for a network-level failure - unreachable host, timeout; a 2xx for an
/// answer that could not be read, see [decodeOrUnreadable]) - most callers
/// only need [message], but a caller that must distinguish a specific,
/// expected non-2xx outcome from a genuine failure (e.g.
/// [SketchController]'s split-then-fall-back-to-endpoint-trim logic reading
/// a 422 as "not applicable here, try the other endpoint" rather than a
/// real error) can check it directly instead of string-matching [message].
class ApiException implements Exception {
  final String message;
  final int? statusCode;

  /// For an answer that could not be read ([decodeOrUnreadable]): the error decoding raised and its stack. A [NoSuchMethodError], [RangeError] or
  /// [StateError] there is usually a wrong-shaped answer but can be a bug in a DTO's `fromJson`; the banner says "unreadable", and whoever
  /// reports errors can still reach what really happened. Null otherwise.
  final Object? cause;
  final StackTrace? causeStackTrace;

  /// A structured refusal's `detail.type` (e.g. `merge_refused`, `redundant_constraint`), or null when the answer carried none.
  final String? detailType;

  /// A `redundant_constraint` refusal's `detail.kind`: "dimension" or "relation" (null otherwise).
  final String? detailKind;

  /// A structured refusal's whole `detail`, for what the two above do not carry (`reason`, `with`); null when there was none.
  final Map<String, dynamic>? detail;

  ApiException(this.message, {this.statusCode, this.cause, this.causeStackTrace, String? detailType, this.detailKind, this.detail})
      : detailType = detailType ?? (detail?['type'] is String ? detail!['type'] as String : null);

  /// Part 4a of docs/bug-report-2026-12-03-sketch-dof-plan.md: the backend refused a new constraint or dimension because it repeats what the
  /// sketch already says (`422 redundant_constraint`). Nothing was added; it is not a conflict, so nothing is taken back.
  bool get isRedundantConstraint => statusCode == 422 && detailType == 'redundant_constraint';

  /// What the user is told for a refusal: [isRedundantConstraint]'s two messages, by kind.
  static String redundantConstraintMessage(String? kind) =>
      kind == 'dimension' ? 'Already defined by other dimensions or relations' : 'Already implied';

  /// Several failures said as one (each message once, in order), keeping a status code: the first one given (B4, from P3's review: the
  /// joined exception had none, so a caller that reads the status could not tell a server's 4xx from a transport failure).
  factory ApiException.joined(Iterable<ApiException> errors) {
    final list = errors.toList();
    return ApiException(
      {for (final e in list) e.message}.join('\n'),
      statusCode: list.map((e) => e.statusCode).whereType<int>().firstOrNull,
    );
  }

  /// The message of an answer that cannot be read ([decodeOrUnreadable]).
  static const String unreadableAnswerMessage = "Could not read the server's answer";

  @override
  String toString() => message;
}

/// Decodes a 2xx answer's [body] and hands it to [onSuccess]. An answer that cannot be read (not JSON, a proxy's HTML page, or JSON of the
/// wrong shape for its DTO: a [FormatException], a [TypeError], a [NoSuchMethodError] on a missing object, a [RangeError] or a [StateError] on a
/// missing list entry, while decoding) is the server's failure, said like any other: an [ApiException] with a short message and the answer's
/// [statusCode] (a 2xx: the server took the request, so it is not retried as a transport failure would be), and a caller's banner shows it. The
/// raw error, which can carry the response body, goes to the log only. An [ApiException] from [onSuccess] and any other error is a bug here and
/// goes through with its stack.
T decodeOrUnreadable<T>(String body, T Function(dynamic decodedBody) onSuccess, {required String name, required int statusCode}) {
  try {
    final decoded = body.isEmpty ? null : jsonDecode(body);
    return onSuccess(decoded);
  } catch (e, st) {
    if (e is FormatException || e is TypeError || e is NoSuchMethodError || e is RangeError || e is StateError) {
      // B4 (B3's review): the last three can also be a bug in a `fromJson`, not the answer: logged as severe, and the error and its stack ride
      // along on the exception ([ApiException.cause]), so mapping them does not lose a client bug.
      final maybeBug = e is NoSuchMethodError || e is RangeError || e is StateError;
      developer.log(maybeBug ? 'unreadable answer (or a bug decoding it)' : 'unreadable answer',
          name: name, error: e, stackTrace: st, level: maybeBug ? 1000 : 800);
      throw ApiException(ApiException.unreadableAnswerMessage, statusCode: statusCode, cause: e, causeStackTrace: st);
    }
    rethrow;
  }
}

class SketchDto {
  final String id;

  /// C3: null for a Sketch anchored to a custom CreatePlaneFeature via the
  /// Document layer (see the backend's `app.sketch.models.Sketch` docstring)
  /// - always populated for a Sketch created through this standalone
  /// `/sketch` API directly. [SketchController._plane]/[PlaneIndicator]
  /// already tolerate a null plane (no indicator shown), so this needs no
  /// further client-side handling beyond the type becoming nullable here.
  final String? plane;
  final String originPointId;

  /// Sketcher-roadmap Phase 5: this Sketch's own discrete orientation
  /// within [plane] - see the backend's `app.sketch.models.Sketch` own
  /// docstring. Meaningless (and always the identity default) for a
  /// `plane == null` Sketch, same as [plane]'s own null case.
  final bool flip;
  final int rotationQuarterTurns;

  /// docs/origin-scope.md 5.2 (O2): world axis (`'x'` / `'y'` / `'z'`) -> the id of the locked construction Line that stands for it, from
  /// the origin Point to a pinned tip. Only the axes parallel to the sketch plane; empty for a bare `/sketch` Sketch and from a backend
  /// older than `origin.sketch_axes`. The Lines and tips are in the ordinary lines / points: the sketcher draws each Line infinite and
  /// never shows, picks or snaps to its tip.
  final Map<String, String> worldAxisLines;

  SketchDto({
    required this.id,
    required this.plane,
    required this.originPointId,
    this.flip = false,
    this.rotationQuarterTurns = 0,
    this.worldAxisLines = const {},
  });

  factory SketchDto.fromJson(Map<String, dynamic> json) => SketchDto(
        id: json['id'] as String,
        plane: json['plane'] as String?,
        originPointId: json['origin_point_id'] as String,
        flip: json['flip'] as bool? ?? false,
        rotationQuarterTurns: (json['rotation_quarter_turns'] as num?)?.toInt() ?? 0,
        worldAxisLines: {
          for (final entry in ((json['world_axis_lines'] as Map<String, dynamic>?) ?? const {}).entries)
            entry.key: entry.value as String,
        },
      );
}

class PointDto {
  final String id;
  final double x;
  final double y;

  /// On-device feedback ("converted edges... the converted entities
  /// should be projected onto the sketch plane and locked at that
  /// projection point"): whether the backend has this Point pinned in
  /// `solve_sketch`'s own fixed group (a live external vertex reference,
  /// or a statically pinned one - see the backend's `PointResponse.
  /// is_locked` and `Sketch.is_point_locked`) - [SketchController] uses
  /// this to exclude such a Point from drag targeting, the same way it
  /// already excludes the sketch origin. Defaults `false` so every
  /// existing call site that builds a [PointDto] by hand (tests, ...)
  /// keeps compiling unchanged.
  final bool isLocked;

  /// DIDSA-VR plan, phase 2: whether the backend made this Point only so the sketch can point at the part's own geometry (`Sketch.reference_ids`). The
  /// sketch draws such a Point quietly and does not offer it for selection or deletion. Defaults `false` (an older backend does not say).
  final bool isReference;

  PointDto({required this.id, required this.x, required this.y, this.isLocked = false, this.isReference = false});

  factory PointDto.fromJson(Map<String, dynamic> json) => PointDto(
        id: json['id'] as String,
        x: (json['x'] as num).toDouble(),
        y: (json['y'] as num).toDouble(),
        isLocked: json['is_locked'] as bool? ?? false,
        isReference: json['is_reference'] as bool? ?? false,
      );
}

class LineDto {
  final String id;
  final String startPointId;
  final String endPointId;
  final double length;
  final bool construction;

  /// See [PointDto.isReference].
  final bool isReference;

  LineDto({
    required this.id,
    required this.startPointId,
    required this.endPointId,
    required this.length,
    this.construction = false,
    this.isReference = false,
  });

  factory LineDto.fromJson(Map<String, dynamic> json) => LineDto(
        id: json['id'] as String,
        startPointId: json['start_point_id'] as String,
        endPointId: json['end_point_id'] as String,
        length: (json['length'] as num).toDouble(),
        construction: json['construction'] as bool? ?? false,
        isReference: json['is_reference'] as bool? ?? false,
      );
}

/// Sketcher-roadmap Phase 4.3 v2: the wire counterpart to the backend's
/// `ExternalEdgeReferenceResponse` - bundles the materialized Line
/// alongside both of its freshly-materialized endpoint Points, so
/// [SketchApiClient.createExternalEdgeReference]'s single round trip
/// carries everything [SketchController.pickReferenceGhostEdge] needs to
/// update local state without a follow-up fetch.
class ExternalEdgeReferenceDto {
  final LineDto line;
  final PointDto startPoint;
  final PointDto endPoint;

  ExternalEdgeReferenceDto({required this.line, required this.startPoint, required this.endPoint});

  factory ExternalEdgeReferenceDto.fromJson(Map<String, dynamic> json) => ExternalEdgeReferenceDto(
        line: LineDto.fromJson(json['line'] as Map<String, dynamic>),
        startPoint: PointDto.fromJson(json['start_point'] as Map<String, dynamic>),
        endPoint: PointDto.fromJson(json['end_point'] as Map<String, dynamic>),
      );
}

/// The backend's `OffsetLineResponse`: the same `line` / `start_point` / `end_point` as [ExternalEdgeReferenceDto], plus W1's `offset_group` (the
/// linked offset's group; null for an unlinked offset). See [SketchApiClient.offsetLine].
class OffsetLineResultDto extends ExternalEdgeReferenceDto {
  final OffsetGroupDto? offsetGroup;

  OffsetLineResultDto({required super.line, required super.startPoint, required super.endPoint, this.offsetGroup});

  factory OffsetLineResultDto.fromJson(Map<String, dynamic> json) => OffsetLineResultDto(
        line: LineDto.fromJson(json['line'] as Map<String, dynamic>),
        startPoint: PointDto.fromJson(json['start_point'] as Map<String, dynamic>),
        endPoint: PointDto.fromJson(json['end_point'] as Map<String, dynamic>),
        offsetGroup: _offsetGroupOf(json),
      );
}

/// Reference-identity overhaul (`docs/reference-identity-design.md`): the wire counterpart to the backend's `ExternalReferenceStatus` - one external-
/// reference Point's health. [status] is `ok`, `followed` (re-found at a new vertex automatically), `potentially_moved` (bound on weaker evidence - confirm
/// or re-attach) or `lost` (not found / consumed / ambiguous - re-attach). [candidates] lists the vertex indices an ambiguous lost reference could be.
class ExternalReferenceStatusDto {
  final String pointId;
  final String bodyId;

  /// What [vertexIndex] indexes: `vertex` (a Body vertex the Point sits on) or `circle_centre` (a circular Body EDGE whose centre the Point sits at - the
  /// Circle / Arc built on it follows the edge's position and radius).
  final String kind;
  final int vertexIndex;
  final String status;
  final String reason;
  final String method;
  final List<int> candidates;

  ExternalReferenceStatusDto({
    required this.pointId,
    required this.bodyId,
    required this.vertexIndex,
    required this.status,
    this.kind = 'vertex',
    this.reason = '',
    this.method = '',
    this.candidates = const [],
  });

  bool get isCircleCentre => kind == 'circle_centre';
  bool get isLost => status == 'lost';
  bool get isPotentiallyMoved => status == 'potentially_moved';

  factory ExternalReferenceStatusDto.fromJson(Map<String, dynamic> json) => ExternalReferenceStatusDto(
        pointId: json['point_id'] as String,
        bodyId: json['body_id'] as String,
        vertexIndex: json['vertex_index'] as int,
        kind: json['kind'] as String? ?? 'vertex',
        status: json['status'] as String? ?? 'ok',
        reason: json['reason'] as String? ?? '',
        method: json['method'] as String? ?? '',
        candidates: (json['candidates'] as List?)?.cast<int>() ?? const [],
      );
}

/// On-device feedback ("when I offset a curved edge it creates a straight
/// line"): the wire counterpart to the backend's `ConvertEdgeResponse` -
/// [SketchApiClient.convertBodyEdge]'s own dedicated DTO, separate from
/// [ExternalEdgeReferenceDto] (still exactly right for
/// `create_external_edge_reference`, which this fix left unchanged, "always
/// a chord" and all) since `convert_body_edge`'s own response can now be
/// *either* [line], [arc], or [circle] - exactly one is ever non-null,
/// mirroring the backend schema's own doc comment. [centerPoint] is only
/// present alongside [arc]/[circle].
///
/// On-device feedback ("offsetting the circular edge of a cylinder fails
/// with a degenerate_edge error"): [circle] is set for a *full* circular
/// Body edge (a cylinder's rim, a drilled hole, ...) - [startPoint]/
/// [endPoint] carry no real information in that case (the backend sets
/// both equal to [centerPoint], since a full circle has no distinct
/// start/end of its own) and should be ignored by [circle]-branch callers.
///
/// Bug report 2026-11-18 part C: an edge that is not in the sketch plane is projected square onto it, so the answer can also be an [ellipse] (a
/// whole circle seen at an angle, or an ellipse), an [ellipseArc] (an arc seen at an angle), a [spline] (a free-form edge; [startPoint] / [endPoint]
/// are its first and last through points) or a lone [point] (a straight edge along the plane's normal; [startPoint] and [endPoint] are that same
/// point). A closed free-form edge makes two splines: the first here, the rest in [more], each in this same shape. On an item of
/// [ConvertSketchResultDto], [sourceEntityId] names the source sketch's entity (or loose point) it was projected from. Every one of these fields is
/// absent from older answers and parses as null / empty.
class ConvertEdgeResultDto {
  final LineDto? line;
  final ArcDto? arc;
  final CircleDto? circle;
  final EllipseDto? ellipse;
  final EllipseArcDto? ellipseArc;
  final SplineDto? spline;
  final PointDto? point;
  final List<ConvertEdgeResultDto> more;
  final String? sourceEntityId;
  final PointDto startPoint;
  final PointDto endPoint;
  final PointDto? centerPoint;

  ConvertEdgeResultDto({
    this.line,
    this.arc,
    this.circle,
    this.ellipse,
    this.ellipseArc,
    this.spline,
    this.point,
    this.more = const [],
    this.sourceEntityId,
    required this.startPoint,
    required this.endPoint,
    this.centerPoint,
  });

  /// The id of the one entity this answer made (or reused), whatever its kind; for a lone [point], the point's id.
  String get madeId => (line?.id ?? arc?.id ?? circle?.id ?? ellipse?.id ?? ellipseArc?.id ?? spline?.id ?? point?.id ?? startPoint.id);

  static T? _optional<T>(Object? value, T Function(Map<String, dynamic>) parse) =>
      value == null ? null : parse(value as Map<String, dynamic>);

  factory ConvertEdgeResultDto.fromJson(Map<String, dynamic> json) => ConvertEdgeResultDto(
        line: _optional(json['line'], LineDto.fromJson),
        arc: _optional(json['arc'], ArcDto.fromJson),
        circle: _optional(json['circle'], CircleDto.fromJson),
        ellipse: _optional(json['ellipse'], EllipseDto.fromJson),
        ellipseArc: _optional(json['ellipse_arc'], EllipseArcDto.fromJson),
        spline: _optional(json['spline'], SplineDto.fromJson),
        point: _optional(json['point'], PointDto.fromJson),
        more: (json['more'] as List?)?.map((e) => ConvertEdgeResultDto.fromJson(e as Map<String, dynamic>)).toList() ?? const [],
        sourceEntityId: json['source_entity_id'] as String?,
        startPoint: PointDto.fromJson(json['start_point'] as Map<String, dynamic>),
        endPoint: PointDto.fromJson(json['end_point'] as Map<String, dynamic>),
        centerPoint: _optional(json['center_point'], PointDto.fromJson),
      );
}

/// Bug report 2026-11-18 part C2: the backend's answer to `convert-entities/sketch` ([SketchApiClient.convertSketchEntities]): every copy made (or
/// already there), each in [ConvertEdgeResultDto]'s shape with its [ConvertEdgeResultDto.sourceEntityId], and the source entities [skipped] (Text,
/// an id that is not in the source, a shape with no size).
class ConvertSketchResultDto {
  final List<ConvertEdgeResultDto> items;
  final List<ConvertSketchSkippedDto> skipped;

  ConvertSketchResultDto({required this.items, this.skipped = const []});

  factory ConvertSketchResultDto.fromJson(Map<String, dynamic> json) => ConvertSketchResultDto(
        items: (json['items'] as List).map((e) => ConvertEdgeResultDto.fromJson(e as Map<String, dynamic>)).toList(),
        skipped: (json['skipped'] as List?)?.map((e) => ConvertSketchSkippedDto.fromJson(e as Map<String, dynamic>)).toList() ?? const [],
      );
}

/// One source entity `convert-entities/sketch` did not convert: [reason] is `text`, `not_found`, `degenerate` or `square_line`; [message] says it in words.
class ConvertSketchSkippedDto {
  final String entityId;
  final String reason;
  final String message;

  ConvertSketchSkippedDto({required this.entityId, required this.reason, this.message = ''});

  factory ConvertSketchSkippedDto.fromJson(Map<String, dynamic> json) => ConvertSketchSkippedDto(
        entityId: json['entity_id'] as String,
        reason: json['reason'] as String,
        message: json['message'] as String? ?? '',
      );
}

/// DIDSA-VR plan, phase 2.2: the backend's `ConvertFaceResponse`. [kind] is `"line"` (a flat face square to the sketch plane: [line] between [startPoint] and
/// [endPoint]) or `"centre"` (a round face whose axis is square to it: [centerPoint] is a live reference at the axis, no shape).
class ConvertFaceResultDto {
  final String kind;
  final LineDto? line;
  final PointDto? startPoint;
  final PointDto? endPoint;
  final PointDto? centerPoint;

  ConvertFaceResultDto({required this.kind, this.line, this.startPoint, this.endPoint, this.centerPoint});

  factory ConvertFaceResultDto.fromJson(Map<String, dynamic> json) => ConvertFaceResultDto(
        kind: json['kind'] as String,
        line: json['line'] == null ? null : LineDto.fromJson(json['line'] as Map<String, dynamic>),
        startPoint: json['start_point'] == null ? null : PointDto.fromJson(json['start_point'] as Map<String, dynamic>),
        endPoint: json['end_point'] == null ? null : PointDto.fromJson(json['end_point'] as Map<String, dynamic>),
        centerPoint: json['center_point'] == null ? null : PointDto.fromJson(json['center_point'] as Map<String, dynamic>),
      );
}

/// Sketcher-roadmap Phase 11: the wire counterpart to the backend's
/// `LineTrimResponse` - the trimmed/extended Line alongside the Point that
/// moved (or was freshly created, per [createdNewPoint]) to the chosen
/// intersection. See [SketchApiClient.trimLine].
class LineTrimResultDto {
  final LineDto line;
  final PointDto movedPoint;
  final bool createdNewPoint;

  LineTrimResultDto({required this.line, required this.movedPoint, required this.createdNewPoint});

  factory LineTrimResultDto.fromJson(Map<String, dynamic> json) => LineTrimResultDto(
        line: LineDto.fromJson(json['line'] as Map<String, dynamic>),
        movedPoint: PointDto.fromJson(json['moved_point'] as Map<String, dynamic>),
        createdNewPoint: json['created_new_point'] as bool,
      );
}

/// On-device feedback follow-up (P37: "trim/extend should prioritize the
/// part of the line clicked"): the wire counterpart to the backend's
/// `LineSplitTrimResponse` - see [SketchApiClient.splitTrimLine].
class LineSplitTrimResultDto {
  final LineDto line1;
  final LineDto line2;

  LineSplitTrimResultDto({required this.line1, required this.line2});

  factory LineSplitTrimResultDto.fromJson(Map<String, dynamic> json) => LineSplitTrimResultDto(
        line1: LineDto.fromJson(json['line1'] as Map<String, dynamic>),
        line2: LineDto.fromJson(json['line2'] as Map<String, dynamic>),
      );
}

/// On-device feedback follow-up (P36: "trim/extend should work on circles
/// curves and splines"): the wire counterpart to the backend's
/// `ArcTrimResponse` - mirrors [LineTrimResultDto] exactly, for an Arc
/// instead of a Line. See [SketchApiClient.trimArc].
class ArcTrimResultDto {
  final ArcDto arc;
  final PointDto movedPoint;
  final bool createdNewPoint;

  ArcTrimResultDto({required this.arc, required this.movedPoint, required this.createdNewPoint});

  factory ArcTrimResultDto.fromJson(Map<String, dynamic> json) => ArcTrimResultDto(
        arc: ArcDto.fromJson(json['arc'] as Map<String, dynamic>),
        movedPoint: PointDto.fromJson(json['moved_point'] as Map<String, dynamic>),
        createdNewPoint: json['created_new_point'] as bool,
      );
}

/// Sketcher-roadmap Phase 9 v1 (Offset Entities): the wire counterpart to
/// the backend's `OffsetCircleResponse` - bundles the offset Circle
/// alongside its own freshly-materialized `radius_point` (the center Point
/// is always reused unchanged, so the client already has it). See
/// [SketchApiClient.offsetCircle].
class OffsetCircleResultDto {
  final CircleDto circle;
  final PointDto radiusPoint;

  /// W1: the linked offset's group (null for an unlinked offset).
  final OffsetGroupDto? offsetGroup;

  OffsetCircleResultDto({required this.circle, required this.radiusPoint, this.offsetGroup});

  factory OffsetCircleResultDto.fromJson(Map<String, dynamic> json) => OffsetCircleResultDto(
        circle: CircleDto.fromJson(json['circle'] as Map<String, dynamic>),
        radiusPoint: PointDto.fromJson(json['radius_point'] as Map<String, dynamic>),
        offsetGroup: _offsetGroupOf(json),
      );
}

/// [OffsetCircleResultDto]'s Arc-shaped sibling - the wire counterpart to
/// `OffsetArcResponse`. See [SketchApiClient.offsetArc].
class OffsetArcResultDto {
  final ArcDto arc;
  final PointDto startPoint;
  final PointDto endPoint;

  /// W1: the linked offset's group (null for an unlinked offset).
  final OffsetGroupDto? offsetGroup;

  OffsetArcResultDto({required this.arc, required this.startPoint, required this.endPoint, this.offsetGroup});

  factory OffsetArcResultDto.fromJson(Map<String, dynamic> json) => OffsetArcResultDto(
        arc: ArcDto.fromJson(json['arc'] as Map<String, dynamic>),
        startPoint: PointDto.fromJson(json['start_point'] as Map<String, dynamic>),
        endPoint: PointDto.fromJson(json['end_point'] as Map<String, dynamic>),
        offsetGroup: _offsetGroupOf(json),
      );
}

/// Offset Entities v2 (on-device feedback: "offset should allow the
/// selection of multiple entities... if the origin lines are connected,
/// the offset lines should be connected"): the wire counterpart to the
/// backend's `OffsetChainResponse` - one new Line or Arc per entity id in
/// the request (same kind as its source), plus every new/reused Point
/// either one of them references, deduplicated (a Point shared at a
/// joined corner appears once). See [SketchApiClient.offsetChain].
class OffsetChainResultDto {
  final List<LineDto> lines;
  final List<ArcDto> arcs;
  final List<PointDto> points;

  /// W1: the linked offset's group (null for an unlinked offset).
  final OffsetGroupDto? offsetGroup;

  OffsetChainResultDto({this.lines = const [], this.arcs = const [], this.points = const [], this.offsetGroup});

  factory OffsetChainResultDto.fromJson(Map<String, dynamic> json) => OffsetChainResultDto(
        lines: [
          for (final line in (json['lines'] as List<dynamic>? ?? const []))
            LineDto.fromJson(line as Map<String, dynamic>),
        ],
        arcs: [
          for (final arc in (json['arcs'] as List<dynamic>? ?? const []))
            ArcDto.fromJson(arc as Map<String, dynamic>),
        ],
        points: [
          for (final point in (json['points'] as List<dynamic>? ?? const []))
            PointDto.fromJson(point as Map<String, dynamic>),
        ],
        offsetGroup: _offsetGroupOf(json),
      );
}

/// P36 (on-device feedback: "trim/extend should work on circles curves and
/// splines"): the wire counterpart to the backend's `CircleTrimResponse` -
/// `arc` is the new entity replacing the trimmed Circle, `prunedPointIds`
/// (on-device feedback: "when... trimming[,] I end up with floating,
/// redundant points") is the old Circle's own `radius_point_id`/
/// `cardinal_point_ids` the new Arc never reuses, already removed
/// server-side - the client should drop them from its own local cache too.
/// See [SketchApiClient.trimCircle].
class CircleTrimResultDto {
  final ArcDto arc;
  final List<String> prunedPointIds;

  CircleTrimResultDto({required this.arc, this.prunedPointIds = const []});

  factory CircleTrimResultDto.fromJson(Map<String, dynamic> json) => CircleTrimResultDto(
        arc: ArcDto.fromJson(json['arc'] as Map<String, dynamic>),
        prunedPointIds: (json['pruned_point_ids'] as List<dynamic>? ?? const [])
            .map((e) => e as String)
            .toList(),
      );
}

/// [CircleTrimResultDto]'s Ellipse-shaped sibling - `ellipseArc` is the new
/// entity replacing the trimmed Ellipse, `prunedPointIds` the old Ellipse's
/// own negative axis-tip Points (plus its own minor-axis Point, never
/// reused - `add_ellipse_arc` always places a fresh one) the new
/// EllipseArc never reuses, already removed server-side. See
/// [SketchApiClient.trimEllipse].
class EllipseTrimResultDto {
  final EllipseArcDto ellipseArc;
  final List<String> prunedPointIds;

  EllipseTrimResultDto({required this.ellipseArc, this.prunedPointIds = const []});

  factory EllipseTrimResultDto.fromJson(Map<String, dynamic> json) => EllipseTrimResultDto(
        ellipseArc: EllipseArcDto.fromJson(json['ellipse_arc'] as Map<String, dynamic>),
        prunedPointIds: (json['pruned_point_ids'] as List<dynamic>? ?? const [])
            .map((e) => e as String)
            .toList(),
      );
}

class CircleDto {
  /// The constraints that only hold this shape together (the backend's `structural_constraint_ids`);
  /// any other constraint touching it is a user constraint a drag must honour.
  final List<String> structuralConstraintIds;

  final String id;
  final String centerPointId;
  final String radiusPointId;
  final double radius;
  final bool construction;

  /// See [PointDto.isReference].
  final bool isReference;

  /// `[north, east, south, west]` - see the backend's
  /// `Circle.cardinal_point_ids` docstring for how each is solver-locked.
  final List<String> cardinalPointIds;

  /// On-device feedback ("converted edges... are not constrained to their
  /// parent edge"): the id of `radius`'s own backing `DistanceConstraint`
  /// (`Sketch.add_circle`'s own doc comment) - always present on the wire
  /// now, but kept nullable here (rather than `required`) so every existing
  /// call site that builds a [CircleDto] by hand (tests, the Pattern/Mirror
  /// merge in `sketch_geometry_3d.dart`) keeps compiling unchanged.
  /// [SketchController._convertBodyEdgeToLocalState] uses this to confirm a
  /// converted Circle's own radius constraint - see that method's own doc
  /// comment for why a freshly-converted Circle needs that and a normally-
  /// drawn one doesn't.
  final String? radiusConstraintId;

  CircleDto({
    this.structuralConstraintIds = const [],
    required this.id,
    required this.centerPointId,
    required this.radiusPointId,
    required this.radius,
    this.construction = false,
    this.isReference = false,
    this.cardinalPointIds = const [],
    this.radiusConstraintId,
  });

  factory CircleDto.fromJson(Map<String, dynamic> json) => CircleDto(
        structuralConstraintIds: (json['structural_constraint_ids'] as List?)?.cast<String>() ?? const [],
        id: json['id'] as String,
        centerPointId: json['center_point_id'] as String,
        radiusPointId: json['radius_point_id'] as String,
        radius: (json['radius'] as num).toDouble(),
        construction: json['construction'] as bool? ?? false,
        isReference: json['is_reference'] as bool? ?? false,
        cardinalPointIds: (json['cardinal_point_ids'] as List<dynamic>? ?? const [])
            .map((e) => e as String)
            .toList(),
        radiusConstraintId: json['radius_constraint_id'] as String?,
      );
}

class ArcDto {
  /// The constraints that only hold this shape together (the backend's `structural_constraint_ids`);
  /// any other constraint touching it is a user constraint a drag must honour.
  final List<String> structuralConstraintIds;

  final String id;
  final String centerPointId;
  final String startPointId;
  final String endPointId;
  final double radius;
  final bool construction;

  /// See [PointDto.isReference].
  final bool isReference;

  /// [CircleDto.radiusConstraintId]'s Arc-shaped sibling - `radius`'s own
  /// backing `DistanceConstraint` id (`Sketch.add_arc`'s own doc comment).
  /// Same nullable-for-compatibility reasoning as that field.
  final String? radiusConstraintId;

  ArcDto({
    this.structuralConstraintIds = const [],
    required this.id,
    required this.centerPointId,
    required this.startPointId,
    required this.endPointId,
    required this.radius,
    this.construction = false,
    this.isReference = false,
    this.radiusConstraintId,
  });

  factory ArcDto.fromJson(Map<String, dynamic> json) => ArcDto(
        structuralConstraintIds: (json['structural_constraint_ids'] as List?)?.cast<String>() ?? const [],
        id: json['id'] as String,
        centerPointId: json['center_point_id'] as String,
        startPointId: json['start_point_id'] as String,
        endPointId: json['end_point_id'] as String,
        radius: (json['radius'] as num).toDouble(),
        construction: json['construction'] as bool? ?? false,
        isReference: json['is_reference'] as bool? ?? false,
        radiusConstraintId: json['radius_constraint_id'] as String?,
      );
}

class EllipseDto {
  /// The constraints that only hold this shape together (the backend's `structural_constraint_ids`);
  /// any other constraint touching it is a user constraint a drag must honour.
  final List<String> structuralConstraintIds;

  final String id;
  final String centerPointId;
  final String majorPointId;
  final String majorPointNegId;
  final String minorPointId;
  final String minorPointNegId;
  final String majorAxisLineId;
  final String minorAxisLineId;
  final double majorRadius;
  final double minorRadius;
  final double rotation;
  final bool construction;

  /// The backend's `is_reference`: a helper a reference convert made (drawn quietly, not offered for selection). Absent in older answers: false.
  final bool isReference;

  /// [CircleDto.radiusConstraintId]'s Ellipse-shaped siblings -
  /// `majorRadius`/`minorRadius`'s own backing `DistanceConstraint` ids
  /// (`Sketch.add_ellipse`'s own doc comment). Nullable for the same
  /// existing-call-site-compatibility reason as [CircleDto.radiusConstraintId].
  final String? majorConstraintId;
  final String? minorConstraintId;

  EllipseDto({
    this.structuralConstraintIds = const [],
    required this.id,
    required this.centerPointId,
    required this.majorPointId,
    required this.majorPointNegId,
    required this.minorPointId,
    required this.minorPointNegId,
    required this.majorAxisLineId,
    required this.minorAxisLineId,
    required this.majorRadius,
    required this.minorRadius,
    required this.rotation,
    this.construction = false,
    this.isReference = false,
    this.majorConstraintId,
    this.minorConstraintId,
  });

  factory EllipseDto.fromJson(Map<String, dynamic> json) => EllipseDto(
        structuralConstraintIds: (json['structural_constraint_ids'] as List?)?.cast<String>() ?? const [],
        id: json['id'] as String,
        centerPointId: json['center_point_id'] as String,
        majorPointId: json['major_point_id'] as String,
        majorPointNegId: json['major_point_neg_id'] as String,
        minorPointId: json['minor_point_id'] as String,
        minorPointNegId: json['minor_point_neg_id'] as String,
        majorAxisLineId: json['major_axis_line_id'] as String,
        minorAxisLineId: json['minor_axis_line_id'] as String,
        majorRadius: (json['major_radius'] as num).toDouble(),
        minorRadius: (json['minor_radius'] as num).toDouble(),
        rotation: (json['rotation'] as num).toDouble(),
        construction: json['construction'] as bool? ?? false,
        isReference: json['is_reference'] as bool? ?? false,
        majorConstraintId: json['major_constraint_id'] as String?,
        minorConstraintId: json['minor_constraint_id'] as String?,
      );
}

/// A partial ellipse - the elliptical analogue of [ArcDto], layered onto
/// an ellipse's own shape the same way [EllipseDto] layers onto
/// [CircleDto]. See the backend's `app.sketch.models.EllipseArc` docstring
/// for why there's no `majorPointNegId`/`minorPointNegId` pair here
/// (unlike [EllipseDto]) - a partial ellipse's natural drag handles are
/// its own [startPointId]/[endPointId] instead.
class EllipseArcDto {
  /// The constraints that only hold this shape together (the backend's `structural_constraint_ids`);
  /// any other constraint touching it is a user constraint a drag must honour.
  final List<String> structuralConstraintIds;

  final String id;
  final String centerPointId;
  final String majorPointId;
  final String minorPointId;
  final String startPointId;
  final String endPointId;
  final String majorAxisLineId;
  final String minorAxisLineId;
  final double majorRadius;
  final double minorRadius;
  final double rotation;
  final bool construction;

  /// See [EllipseDto.isReference].
  final bool isReference;

  EllipseArcDto({
    this.structuralConstraintIds = const [],
    required this.id,
    required this.centerPointId,
    required this.majorPointId,
    required this.minorPointId,
    required this.startPointId,
    required this.endPointId,
    required this.majorAxisLineId,
    required this.minorAxisLineId,
    required this.majorRadius,
    required this.minorRadius,
    required this.rotation,
    this.construction = false,
    this.isReference = false,
  });

  factory EllipseArcDto.fromJson(Map<String, dynamic> json) => EllipseArcDto(
        structuralConstraintIds: (json['structural_constraint_ids'] as List?)?.cast<String>() ?? const [],
        id: json['id'] as String,
        centerPointId: json['center_point_id'] as String,
        majorPointId: json['major_point_id'] as String,
        minorPointId: json['minor_point_id'] as String,
        startPointId: json['start_point_id'] as String,
        endPointId: json['end_point_id'] as String,
        majorAxisLineId: json['major_axis_line_id'] as String,
        minorAxisLineId: json['minor_axis_line_id'] as String,
        majorRadius: (json['major_radius'] as num).toDouble(),
        minorRadius: (json['minor_radius'] as num).toDouble(),
        rotation: (json['rotation'] as num).toDouble(),
        construction: json['construction'] as bool? ?? false,
        isReference: json['is_reference'] as bool? ?? false,
      );
}

/// A regular N-gon - see the backend's `app.sketch.models.Polygon`
/// docstring for how [vertexPointIds]/[lineIds] are ordered and what the
/// solver constraint chain underneath them does. Bug fix (sketcher-roadmap
/// feedback round): Polygon used to have no persisted entity at all, just
/// plain Points/Lines/Constraints the client orchestrated across several
/// calls - this DTO is new alongside the backend entity.
class PolygonDto {
  final String id;
  final String centerPointId;
  final List<String> vertexPointIds;
  final List<String> lineIds;

  /// One real construction Line per vertex (center to that vertex) - never
  /// user-facing, same "always-on, auto-created" precedent as
  /// [EllipseDto]'s own `majorAxisLineId`/`minorAxisLineId`. See the
  /// backend's `app.sketch.models.Polygon.radial_line_ids` doc comment for
  /// why these exist at all (pinning each vertex's own central angle,
  /// rather than the edges' own turn angle, is what keeps a Polygon
  /// genuinely non-redundant and robust under drag - see that class's own
  /// docstring).
  final List<String> radialLineIds;
  final double radius;
  final int sides;
  final bool construction;

  /// On-device feedback ("the 2 construction circles should be drawn and
  /// visible to the user to dimension and use in the sketch") - null
  /// unless the polygon was created with `referenceCircles: true` (see
  /// [SketchApiClient.createPolygon]'s own doc comment).
  final String? circumscribedCircleId;
  final String? inscribedCircleId;

  /// [CircleDto.radiusConstraintId]'s Polygon-shaped sibling - `radius`'s
  /// own backing `DistanceConstraint` id (`Sketch.add_polygon`'s own doc
  /// comment). Same nullable-for-compatibility reasoning as that field.
  final String? radiusConstraintId;

  /// Every constraint the Polygon (and its reference circles) own purely to
  /// hold the regular shape - see the backend's `PolygonResponse.
  /// structural_constraint_ids`. Any other constraint touching the Polygon
  /// is a user constraint that dragging must honour.
  final List<String> structuralConstraintIds;

  PolygonDto({
    required this.id,
    required this.centerPointId,
    required this.vertexPointIds,
    required this.lineIds,
    required this.radialLineIds,
    required this.radius,
    required this.sides,
    this.construction = false,
    this.circumscribedCircleId,
    this.inscribedCircleId,
    this.radiusConstraintId,
    this.structuralConstraintIds = const [],
  });

  factory PolygonDto.fromJson(Map<String, dynamic> json) => PolygonDto(
        id: json['id'] as String,
        centerPointId: json['center_point_id'] as String,
        vertexPointIds: (json['vertex_point_ids'] as List).cast<String>(),
        lineIds: (json['line_ids'] as List).cast<String>(),
        radialLineIds: (json['radial_line_ids'] as List).cast<String>(),
        radius: (json['radius'] as num).toDouble(),
        sides: json['sides'] as int,
        construction: json['construction'] as bool? ?? false,
        circumscribedCircleId: json['circumscribed_circle_id'] as String?,
        inscribedCircleId: json['inscribed_circle_id'] as String?,
        radiusConstraintId: json['radius_constraint_id'] as String?,
        structuralConstraintIds:
            (json['structural_constraint_ids'] as List?)?.cast<String>() ?? const [],
      );
}

class SlotDto {
  /// The constraints that only hold this shape together (the backend's `structural_constraint_ids`);
  /// any other constraint touching it is a user constraint a drag must honour.
  final List<String> structuralConstraintIds;

  final String id;
  final String center1PointId;
  final String center2PointId;
  final String centerlineId;
  final String arc1Id;
  final String arc2Id;
  final String line1Id;
  final String line2Id;
  final String aPointId;
  final String bPointId;
  final String cPointId;
  final String dPointId;
  final double radius;
  final bool construction;

  /// [CircleDto.radiusConstraintId]'s Slot-shaped sibling - `radius`'s own
  /// backing `DistanceConstraint` id (arc1's own, reused - see
  /// `Sketch.add_slot`'s own doc comment). Same nullable-for-compatibility
  /// reasoning as that field.
  final String? radiusConstraintId;

  /// The two construction chords across the end caps (a to b, c to d) that hold each centre between its
  /// rim Points (DOF plan part 4d). Null from a backend older than 4d, whose Slots have none.
  final String? chord1Id;
  final String? chord2Id;

  SlotDto({
    this.structuralConstraintIds = const [],
    required this.id,
    required this.center1PointId,
    required this.center2PointId,
    required this.centerlineId,
    required this.arc1Id,
    required this.arc2Id,
    required this.line1Id,
    required this.line2Id,
    required this.aPointId,
    required this.bPointId,
    required this.cPointId,
    required this.dPointId,
    required this.radius,
    this.construction = false,
    this.radiusConstraintId,
    this.chord1Id,
    this.chord2Id,
  });

  factory SlotDto.fromJson(Map<String, dynamic> json) => SlotDto(
        structuralConstraintIds: (json['structural_constraint_ids'] as List?)?.cast<String>() ?? const [],
        id: json['id'] as String,
        center1PointId: json['center1_point_id'] as String,
        center2PointId: json['center2_point_id'] as String,
        centerlineId: json['centerline_id'] as String,
        arc1Id: json['arc1_id'] as String,
        arc2Id: json['arc2_id'] as String,
        line1Id: json['line1_id'] as String,
        line2Id: json['line2_id'] as String,
        aPointId: json['a_point_id'] as String,
        bPointId: json['b_point_id'] as String,
        cPointId: json['c_point_id'] as String,
        dPointId: json['d_point_id'] as String,
        radius: (json['radius'] as num).toDouble(),
        construction: json['construction'] as bool? ?? false,
        radiusConstraintId: json['radius_constraint_id'] as String?,
        chord1Id: json['chord1_id'] as String?,
        chord2Id: json['chord2_id'] as String?,
      );
}

class RectangleDto {
  /// The constraints that only hold this shape together (the backend's `structural_constraint_ids`);
  /// any other constraint touching it is a user constraint a drag must honour.
  final List<String> structuralConstraintIds;

  final String id;
  final List<String> cornerPointIds;
  final List<String> lineIds;
  final bool axisAligned;
  final String? centerPointId;
  final String? diagonalLineId;
  final String? diagonal2LineId;
  final bool construction;

  RectangleDto({
    this.structuralConstraintIds = const [],
    required this.id,
    required this.cornerPointIds,
    required this.lineIds,
    required this.axisAligned,
    this.centerPointId,
    this.diagonalLineId,
    this.diagonal2LineId,
    this.construction = false,
  });

  factory RectangleDto.fromJson(Map<String, dynamic> json) => RectangleDto(
        structuralConstraintIds: (json['structural_constraint_ids'] as List?)?.cast<String>() ?? const [],
        id: json['id'] as String,
        cornerPointIds: (json['corner_point_ids'] as List).cast<String>(),
        lineIds: (json['line_ids'] as List).cast<String>(),
        axisAligned: json['axis_aligned'] as bool,
        centerPointId: json['center_point_id'] as String?,
        diagonalLineId: json['diagonal_line_id'] as String?,
        diagonal2LineId: json['diagonal2_line_id'] as String?,
        construction: json['construction'] as bool? ?? false,
      );
}

class SplineDto {
  final String id;
  final List<String> throughPointIds;
  final List<String> controlPointIds;
  final bool construction;

  /// See [EllipseDto.isReference].
  final bool isReference;

  SplineDto({
    required this.id,
    required this.throughPointIds,
    required this.controlPointIds,
    this.construction = false,
    this.isReference = false,
  });

  factory SplineDto.fromJson(Map<String, dynamic> json) => SplineDto(
        id: json['id'] as String,
        throughPointIds: (json['through_point_ids'] as List).cast<String>(),
        controlPointIds: (json['control_point_ids'] as List).cast<String>(),
        construction: json['construction'] as bool? ?? false,
        isReference: json['is_reference'] as bool? ?? false,
      );
}

/// Every field of a Text that a create, an update and a preview take, apart from its anchor Point and the construction flag
/// (`docs/text-tool-worker-briefs.md`, "Agreed between sessions"; the server's `TextCreate` holds the allowed values). One value, so
/// that no field is dropped between the answer, the cached view, the panel's draft and an undo.
class TextFields {
  final String content;
  final String font;
  final bool bold;
  final bool italic;

  /// Millimetres: the height of a capital letter.
  final double size;

  /// "left", "center" or "right".
  final String align;

  /// "baseline", "top", "middle" or "bottom".
  final String verticalAlign;

  /// Extra room after each letter, in % of [size].
  final double letterSpacing;

  /// Times the font's own line height.
  final double lineSpacing;
  final bool mirrored;
  final double rotationDegrees;

  /// The curves the text follows, each joined to the next. Empty: it is straight.
  final List<String> pathEntityIds;

  /// The other way along the curves, and so on their other side.
  final bool pathReversed;

  /// The letters evenly over the whole of the curves.
  final bool pathSpread;

  const TextFields({
    required this.content,
    this.font = 'Open Sans',
    this.bold = false,
    this.italic = false,
    this.size = 10,
    this.align = 'left',
    this.verticalAlign = 'baseline',
    this.letterSpacing = 0,
    this.lineSpacing = 1,
    this.mirrored = false,
    this.rotationDegrees = 0,
    this.pathEntityIds = const [],
    this.pathReversed = false,
    this.pathSpread = false,
  });

  factory TextFields.fromJson(Map<String, dynamic> json) => TextFields(
        content: json['content'] as String,
        font: json['font'] as String,
        bold: json['bold'] as bool? ?? false,
        italic: json['italic'] as bool? ?? false,
        size: (json['size'] as num).toDouble(),
        align: json['align'] as String? ?? 'left',
        verticalAlign: json['vertical_align'] as String? ?? 'baseline',
        letterSpacing: (json['letter_spacing'] as num?)?.toDouble() ?? 0,
        lineSpacing: (json['line_spacing'] as num?)?.toDouble() ?? 1,
        mirrored: json['mirrored'] as bool? ?? false,
        rotationDegrees: (json['rotation_degrees'] as num?)?.toDouble() ?? 0,
        pathEntityIds: (json['path_entity_ids'] as List?)?.cast<String>() ?? const [],
        pathReversed: json['path_reversed'] as bool? ?? false,
        pathSpread: json['path_spread'] as bool? ?? false,
      );

  Map<String, Object> toJson() => {
        'content': content,
        'font': font,
        'bold': bold,
        'italic': italic,
        'size': size,
        'align': align,
        'vertical_align': verticalAlign,
        'letter_spacing': letterSpacing,
        'line_spacing': lineSpacing,
        'mirrored': mirrored,
        'rotation_degrees': rotationDegrees,
        'path_entity_ids': pathEntityIds,
        'path_reversed': pathReversed,
        'path_spread': pathSpread,
      };

  /// The fields that differ from [old], by their names in the API: what an update sends.
  Map<String, Object> changesFrom(TextFields old) {
    final before = old.toJson();
    return {
      for (final entry in toJson().entries)
        if (!_same(before[entry.key]!, entry.value)) entry.key: entry.value,
    };
  }

  static bool _same(Object a, Object b) {
    if (a is! List || b is! List) return a == b;
    return a.length == b.length && [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((same) => same);
  }

  /// These fields with [changes] (named as in [toJson]) made.
  TextFields withChanges(Map<String, Object> changes) => TextFields.fromJson({...toJson(), ...changes});

  @override
  bool operator ==(Object other) => other is TextFields && other.changesFrom(this).isEmpty;

  @override
  int get hashCode => Object.hashAll([for (final value in toJson().values) value is List ? Object.hashAll(value) : value]);

  @override
  String toString() => 'TextFields(${toJson()})';
}

class TextDto {
  final String id;
  final String anchorPointId;
  final TextFields fields;
  final bool construction;

  const TextDto({required this.id, required this.anchorPointId, required this.fields, this.construction = false});

  factory TextDto.fromJson(Map<String, dynamic> json) => TextDto(
        id: json['id'] as String,
        anchorPointId: json['anchor_point_id'] as String,
        fields: TextFields.fromJson(json),
        construction: json['construction'] as bool? ?? false,
      );
}

/// One of the fonts a Text can have (`GET /sketch/text-fonts`), and which cuts it has.
class TextFontDto {
  final String name;

  /// "simple", "technical" or "decorative".
  final String group;
  final bool bold;
  final bool italic;

  const TextFontDto({required this.name, required this.group, this.bold = false, this.italic = false});

  factory TextFontDto.fromJson(Map<String, dynamic> json) => TextFontDto(
        name: json['name'] as String,
        group: json['group'] as String,
        bold: json['bold'] as bool? ?? false,
        italic: json['italic'] as bool? ?? false,
      );
}

/// One glyph contour from `GET .../texts/{id}/preview` - `outer`/each of
/// `holes` a closed `(x, y)` polyline, already positioned/rotated by the
/// server per the owning Text's own anchor Point/`rotationDegrees` (see
/// the backend's `TextContourResponse` docstring - no extra client-side
/// transform is needed to draw these directly).
class TextContourDto {
  final List<(double, double)> outer;
  final List<List<(double, double)>> holes;

  const TextContourDto({required this.outer, this.holes = const []});

  static (double, double) _point(dynamic json) {
    final list = json as List;
    return ((list[0] as num).toDouble(), (list[1] as num).toDouble());
  }

  factory TextContourDto.fromJson(Map<String, dynamic> json) => TextContourDto(
        outer: (json['outer'] as List).map(_point).toList(),
        holes: (json['holes'] as List)
            .map((hole) => (hole as List).map(_point).toList())
            .toList(),
      );
}

/// A Text's outline as the server lays it out: the letters' [contours] and the block's [box], both placed and turned.
class TextPreviewDto {
  final List<TextContourDto> contours;

  /// The block's four corners: bottom left, bottom right, top right, top left as the text reads (a mirrored text's "left" is on the
  /// right). Empty for a text that follows a curve.
  final List<(double, double)> box;

  /// For such a text, the place on the curve it is at (the nearest to its anchor), and which curve that is.
  final ({String entityId, double x, double y})? pathPlace;

  const TextPreviewDto({required this.contours, this.box = const [], this.pathPlace});

  factory TextPreviewDto.fromJson(Map<String, dynamic> json) => TextPreviewDto(
        contours: (json['contours'] as List).map((e) => TextContourDto.fromJson(e as Map<String, dynamic>)).toList(),
        box: (json['box'] as List?)?.map(TextContourDto._point).toList() ?? const [],
        pathPlace: switch (json['path_place']) {
          {'entity_id': final String id, 'x': final num x, 'y': final num y} => (entityId: id, x: x.toDouble(), y: y.toDouble()),
          _ => null,
        },
      );
}

/// Base type for the backend's discriminated Constraint union (Stage 12) -
/// see app/sketch/schemas.py's `ConstraintResponse`. Used by the client both
/// to *render* existing constraints (Stage 12 item 10's dimension overlays)
/// and, since Stage 13, to recognize an already-existing `DistanceConstraint`
/// so a dimension-ghost confirm can PATCH it instead of creating a duplicate
/// (see SketchApiClient.createDistanceConstraint/updateConstraintValue).
abstract class ConstraintDto {
  final String id;

  /// Where the user put this dimension's label, as saved on the backend with the sketch (null: use the default place, or no server support).
  /// Only the list calls fill it; [SketchController] keeps the live copy of every placement.
  final DimensionLabelPlacement? label;
  const ConstraintDto({required this.id, this.label});

  /// Dispatches on the backend's `type` discriminator, defaulting to
  /// [DistanceConstraintDto] when absent - mirrors the backend's own
  /// smart-union fallback (see DistanceConstraintCreate's `type` default).
  static ConstraintDto fromJson(Map<String, dynamic> json) {
    switch (json['type'] as String?) {
      case 'vertical':
        return VerticalConstraintDto.fromJson(json);
      case 'horizontal':
        return HorizontalConstraintDto.fromJson(json);
      case 'angle':
        return AngleConstraintDto.fromJson(json);
      case 'coincident':
        return CoincidentConstraintDto.fromJson(json);
      case 'concentric':
        return ConcentricConstraintDto.fromJson(json);
      case 'parallel':
        return ParallelConstraintDto.fromJson(json);
      case 'perpendicular':
        return PerpendicularConstraintDto.fromJson(json);
      case 'equal_length':
        return EqualLengthConstraintDto.fromJson(json);
      case 'collinear':
        return CollinearConstraintDto.fromJson(json);
      case 'line_distance':
        return LineDistanceConstraintDto.fromJson(json);
      case 'point_line_distance':
        return PointLineDistanceConstraintDto.fromJson(json);
      case 'at_midpoint':
        return AtMidpointConstraintDto.fromJson(json);
      case 'spline_tangent':
        return SplineTangentConstraintDto.fromJson(json);
      case 'tangent':
        return TangentConstraintDto.fromJson(json);
      case 'curve_tangent':
        return CurveTangentConstraintDto.fromJson(json);
      case 'equal_radius':
        return EqualRadiusConstraintDto.fromJson(json);
      case 'point_on_line':
        return PointOnLineConstraintDto.fromJson(json);
      case 'point_on_circle':
        return PointOnCircleConstraintDto.fromJson(json);
      case 'point_on_ellipse':
        return PointOnEllipseConstraintDto.fromJson(json);
      case 'fixed':
        return FixedConstraintDto.fromJson(json);
      case 'arc_length':
        return ArcLengthConstraintDto.fromJson(json);
      case 'horizontal_angle':
        return HorizontalAngleConstraintDto.fromJson(json);
      case 'point_angle':
        return PointAngleConstraintDto.fromJson(json);
      case 'point_circle_distance':
        return PointCircleDistanceConstraintDto.fromJson(json);
      case 'circle_distance':
        return CircleCircleDistanceConstraintDto.fromJson(json);
      case 'line_circle_distance':
        return LineCircleDistanceConstraintDto.fromJson(json);
      default:
        return DistanceConstraintDto.fromJson(json);
    }
  }
}

class DistanceConstraintDto extends ConstraintDto {
  final String pointAId;
  final String pointBId;
  final double distance;

  /// "linear" (default), "horizontal", or "vertical" - see
  /// [SketchApiClient.createDistanceConstraint]'s doc comment (Prompt B
  /// item B3).
  final String orientation;

  /// True for a size-defining DistanceConstraint a shape tool auto-created
  /// purely to pin geometry rigid at placement time, before the user has
  /// confirmed a real size - see backend `DistanceConstraint.provisional`'s
  /// own doc comment. The solver skips it entirely, so it removes zero DOF
  /// until confirmed; the client must not render it as a dimension either.
  final bool provisional;

  const DistanceConstraintDto({
    required super.id,
    super.label,
    required this.pointAId,
    required this.pointBId,
    required this.distance,
    this.orientation = 'linear',
    this.provisional = false,
  });

  factory DistanceConstraintDto.fromJson(Map<String, dynamic> json) => DistanceConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        pointAId: json['point_a_id'] as String,
        pointBId: json['point_b_id'] as String,
        distance: (json['distance'] as num).toDouble(),
        orientation: json['orientation'] as String? ?? 'linear',
        provisional: json['provisional'] as bool? ?? false,
      );
}

class VerticalConstraintDto extends ConstraintDto {
  final String lineId;
  final String pointAId;
  final String pointBId;

  const VerticalConstraintDto({
    required super.id,
    super.label,
    required this.lineId,
    required this.pointAId,
    required this.pointBId,
  });

  factory VerticalConstraintDto.fromJson(Map<String, dynamic> json) => VerticalConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        lineId: json['line_id'] as String,
        pointAId: json['point_a_id'] as String,
        pointBId: json['point_b_id'] as String,
      );
}

class HorizontalConstraintDto extends ConstraintDto {
  final String lineId;
  final String pointAId;
  final String pointBId;

  const HorizontalConstraintDto({
    required super.id,
    super.label,
    required this.lineId,
    required this.pointAId,
    required this.pointBId,
  });

  factory HorizontalConstraintDto.fromJson(Map<String, dynamic> json) => HorizontalConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        lineId: json['line_id'] as String,
        pointAId: json['point_a_id'] as String,
        pointBId: json['point_b_id'] as String,
      );
}

class AngleConstraintDto extends ConstraintDto {
  final String line1Id;
  final String line2Id;
  final double angleDegrees;

  /// Which of the four angles at the vertex [angleDegrees] is (0-3, see `angle_rays.dart` [angleRays]); null for a constraint saved
  /// before the backend had the field, drawn with the "nearest" rule.
  final int? quadrant;

  const AngleConstraintDto({
    required super.id,
    super.label,
    required this.line1Id,
    required this.line2Id,
    required this.angleDegrees,
    this.quadrant,
  });

  factory AngleConstraintDto.fromJson(Map<String, dynamic> json) => AngleConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        line1Id: json['line1_id'] as String,
        line2Id: json['line2_id'] as String,
        angleDegrees: (json['angle_degrees'] as num).toDouble(),
        quadrant: (json['quadrant'] as num?)?.toInt(),
      );
}

class CoincidentConstraintDto extends ConstraintDto {
  final String pointAId;
  final String pointBId;

  const CoincidentConstraintDto({
    required super.id,
    super.label,
    required this.pointAId,
    required this.pointBId,
  });

  factory CoincidentConstraintDto.fromJson(Map<String, dynamic> json) => CoincidentConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        pointAId: json['point_a_id'] as String,
        pointBId: json['point_b_id'] as String,
      );
}

/// Ties two Circles'/Arcs' centres together - the curved-entity counterpart
/// of [CoincidentConstraintDto]. See backend `ConcentricConstraint`'s doc
/// comment.
class ConcentricConstraintDto extends ConstraintDto {
  final String entity1Id;
  final String entity2Id;
  final String center1PointId;
  final String center2PointId;

  const ConcentricConstraintDto({
    required super.id,
    super.label,
    required this.entity1Id,
    required this.entity2Id,
    required this.center1PointId,
    required this.center2PointId,
  });

  factory ConcentricConstraintDto.fromJson(Map<String, dynamic> json) => ConcentricConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        entity1Id: json['entity1_id'] as String,
        entity2Id: json['entity2_id'] as String,
        center1PointId: json['center1_point_id'] as String,
        center2PointId: json['center2_point_id'] as String,
      );
}

class ParallelConstraintDto extends ConstraintDto {
  final String line1Id;
  final String line2Id;

  const ParallelConstraintDto({
    required super.id,
    super.label,
    required this.line1Id,
    required this.line2Id,
  });

  factory ParallelConstraintDto.fromJson(Map<String, dynamic> json) => ParallelConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        line1Id: json['line1_id'] as String,
        line2Id: json['line2_id'] as String,
      );
}

class PerpendicularConstraintDto extends ConstraintDto {
  final String line1Id;
  final String line2Id;

  const PerpendicularConstraintDto({
    required super.id,
    super.label,
    required this.line1Id,
    required this.line2Id,
  });

  factory PerpendicularConstraintDto.fromJson(Map<String, dynamic> json) => PerpendicularConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        line1Id: json['line1_id'] as String,
        line2Id: json['line2_id'] as String,
      );
}

class EqualLengthConstraintDto extends ConstraintDto {
  final String line1Id;
  final String line2Id;

  const EqualLengthConstraintDto({
    required super.id,
    super.label,
    required this.line1Id,
    required this.line2Id,
  });

  factory EqualLengthConstraintDto.fromJson(Map<String, dynamic> json) => EqualLengthConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        line1Id: json['line1_id'] as String,
        line2Id: json['line2_id'] as String,
      );
}

class CollinearConstraintDto extends ConstraintDto {
  final String line1Id;
  final String line2Id;

  const CollinearConstraintDto({
    required super.id,
    super.label,
    required this.line1Id,
    required this.line2Id,
  });

  factory CollinearConstraintDto.fromJson(Map<String, dynamic> json) => CollinearConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        line1Id: json['line1_id'] as String,
        line2Id: json['line2_id'] as String,
      );
}

/// Stage 16 item 9's fix: a line-to-line distance dimension now PATCHes/
/// creates this directly against the two Lines (see
/// SketchApiClient.createLineDistanceConstraint), instead of the old
/// approach of materializing a midpoint Point on each Line and constraining
/// a plain [DistanceConstraintDto] between those two new Points.
class LineDistanceConstraintDto extends ConstraintDto {
  final String line1Id;
  final String line2Id;
  final double distance;

  const LineDistanceConstraintDto({
    required super.id,
    super.label,
    required this.line1Id,
    required this.line2Id,
    required this.distance,
  });

  factory LineDistanceConstraintDto.fromJson(Map<String, dynamic> json) => LineDistanceConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        line1Id: json['line1_id'] as String,
        line2Id: json['line2_id'] as String,
        distance: (json['distance'] as num).toDouble(),
      );
}

/// Stage 21 item 3's midpoint fix: pins the perpendicular distance from an
/// arbitrary Point to a Line - generalizes [LineDistanceConstraintDto]
/// (anchored at a second Line's own start Point) to any Point id, so
/// SketchController.materializeMidpoint can pin a new Point onto a Line's
/// infinite extension (distance 0) without it being one of that Line's own
/// endpoints.
class PointLineDistanceConstraintDto extends ConstraintDto {
  final String pointId;
  final String lineId;
  final double distance;

  const PointLineDistanceConstraintDto({
    required super.id,
    super.label,
    required this.pointId,
    required this.lineId,
    required this.distance,
  });

  factory PointLineDistanceConstraintDto.fromJson(Map<String, dynamic> json) =>
      PointLineDistanceConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        pointId: json['point_id'] as String,
        lineId: json['line_id'] as String,
        distance: (json['distance'] as num).toDouble(),
      );
}

/// Stage 22 item 1's fix: pins a Point to a Line's geometric midpoint via
/// py-slvs's native SLVS_C_AT_MIDPOINT primitive, replacing the Stage 21
/// [PointLineDistanceConstraintDto](distance 0) + [DistanceConstraintDto]
/// (half-length) pair SketchController.materializeMidpoint used to create -
/// no numeric value field, since the solver tracks the midpoint directly as
/// the Line's endpoints move.
class AtMidpointConstraintDto extends ConstraintDto {
  final String pointId;
  final String lineId;

  const AtMidpointConstraintDto({
    required super.id,
    super.label,
    required this.pointId,
    required this.lineId,
  });

  factory AtMidpointConstraintDto.fromJson(Map<String, dynamic> json) => AtMidpointConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        pointId: json['point_id'] as String,
        lineId: json['line_id'] as String,
      );
}

/// `Sketch.add_spline`'s own internal, non-user-editable constraint (see
/// the backend `SplineTangentConstraint`'s docstring) - the client never
/// creates one of these directly, only ever receives it back from
/// [SketchApiClient.listConstraints] as part of a Spline's auto-created
/// state, so there's no matching `createXConstraint` call for it (unlike
/// every other [ConstraintDto] subtype here).
class SplineTangentConstraintDto extends ConstraintDto {
  final String splineId;
  final String segmentAP0;
  final String segmentAP1;
  final String segmentAP2;
  final String segmentAP3;
  final String segmentBP0;
  final String segmentBP1;
  final String segmentBP2;
  final String segmentBP3;

  const SplineTangentConstraintDto({
    required super.id,
    super.label,
    required this.splineId,
    required this.segmentAP0,
    required this.segmentAP1,
    required this.segmentAP2,
    required this.segmentAP3,
    required this.segmentBP0,
    required this.segmentBP1,
    required this.segmentBP2,
    required this.segmentBP3,
  });

  factory SplineTangentConstraintDto.fromJson(Map<String, dynamic> json) => SplineTangentConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        splineId: json['spline_id'] as String,
        segmentAP0: json['segment_a_p0'] as String,
        segmentAP1: json['segment_a_p1'] as String,
        segmentAP2: json['segment_a_p2'] as String,
        segmentAP3: json['segment_a_p3'] as String,
        segmentBP0: json['segment_b_p0'] as String,
        segmentBP1: json['segment_b_p1'] as String,
        segmentBP2: json['segment_b_p2'] as String,
        segmentBP3: json['segment_b_p3'] as String,
      );
}

/// A Slot's/`SketchController.createTangentConstraint`'s own Circle-or-Arc
/// to Line tangency constraint - see backend `TangentConstraint`'s doc
/// comment for why it's expressed as a centre-to-rim distance rather than
/// py-slvs's native arc-of-circle entity.
class TangentConstraintDto extends ConstraintDto {
  final String centerPointId;
  final String radiusPointId;
  final String lineId;

  const TangentConstraintDto({
    required super.id,
    super.label,
    required this.centerPointId,
    required this.radiusPointId,
    required this.lineId,
  });

  factory TangentConstraintDto.fromJson(Map<String, dynamic> json) => TangentConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        centerPointId: json['center_point_id'] as String,
        radiusPointId: json['radius_point_id'] as String,
        lineId: json['line_id'] as String,
      );
}

/// Two Arcs meeting smoothly at a shared endpoint Point (an S-curve, or a
/// Slot-style corner) - [TangentConstraintDto]'s curve-curve sibling. Only
/// ever two Arcs (never a Circle, which has no endpoint Point to share) -
/// see backend `CurveTangentConstraint`'s own doc comment for why the
/// tangency condition is "the shared Point is collinear with both centres"
/// rather than a Line-distance/radius-equality term.
class CurveTangentConstraintDto extends ConstraintDto {
  final String entity1Id;
  final String entity2Id;
  final String center1PointId;
  final String center2PointId;
  final String sharedPointId;

  const CurveTangentConstraintDto({
    required super.id,
    super.label,
    required this.entity1Id,
    required this.entity2Id,
    required this.center1PointId,
    required this.center2PointId,
    required this.sharedPointId,
  });

  factory CurveTangentConstraintDto.fromJson(Map<String, dynamic> json) => CurveTangentConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        entity1Id: json['entity1_id'] as String,
        entity2Id: json['entity2_id'] as String,
        center1PointId: json['center1_point_id'] as String,
        center2PointId: json['center2_point_id'] as String,
        sharedPointId: json['shared_point_id'] as String,
      );
}

/// Ties two Circles'/Arcs' radii together (e.g. a Slot's two end-cap Arcs)
/// without a second independently-editable radius dimension - see backend
/// `EqualRadiusConstraint`'s doc comment.
class EqualRadiusConstraintDto extends ConstraintDto {
  final String center1PointId;
  final String radius1PointId;
  final String center2PointId;
  final String radius2PointId;

  const EqualRadiusConstraintDto({
    required super.id,
    super.label,
    required this.center1PointId,
    required this.radius1PointId,
    required this.center2PointId,
    required this.radius2PointId,
  });

  factory EqualRadiusConstraintDto.fromJson(Map<String, dynamic> json) => EqualRadiusConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        center1PointId: json['center1_point_id'] as String,
        radius1PointId: json['radius1_point_id'] as String,
        center2PointId: json['center2_point_id'] as String,
        radius2PointId: json['radius2_point_id'] as String,
      );
}

/// The "Line" half of "point coincident to line/curve" - pins a Point onto
/// a Line's own infinite extension. See backend `PointOnLineConstraint`.
class PointOnLineConstraintDto extends ConstraintDto {
  final String pointId;
  final String lineId;

  const PointOnLineConstraintDto({
    required super.id,
    super.label,
    required this.pointId,
    required this.lineId,
  });

  factory PointOnLineConstraintDto.fromJson(Map<String, dynamic> json) => PointOnLineConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        pointId: json['point_id'] as String,
        lineId: json['line_id'] as String,
      );
}

/// The curved-entity half of "point coincident to line/curve" - pins a
/// Point onto a Circle's or Arc's own circular locus. See backend
/// `PointOnCircleConstraint`.
class PointOnCircleConstraintDto extends ConstraintDto {
  final String pointId;
  final String circleOrArcId;

  /// Captured at creation time, same as [TangentConstraintDto]'s own
  /// centerPointId/radiusPointId - lets the local solver dispatch this
  /// constraint directly without a second lookup back to the Circle/Arc
  /// entity.
  final String centerPointId;
  final String radiusPointId;

  const PointOnCircleConstraintDto({
    required super.id,
    super.label,
    required this.pointId,
    required this.circleOrArcId,
    required this.centerPointId,
    required this.radiusPointId,
  });

  factory PointOnCircleConstraintDto.fromJson(Map<String, dynamic> json) => PointOnCircleConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        pointId: json['point_id'] as String,
        circleOrArcId: json['circle_or_arc_id'] as String,
        centerPointId: json['center_point_id'] as String,
        radiusPointId: json['radius_point_id'] as String,
      );
}

/// The ellipse half of "point coincident to line/curve" - pins a Point onto
/// an Ellipse's own curve via the Trammel of Archimedes. See backend
/// `PointOnEllipseConstraint`.
class PointOnEllipseConstraintDto extends ConstraintDto {
  final String pointId;
  final String ellipseId;

  /// Captured at creation time, same rationale as
  /// [PointOnCircleConstraintDto]'s own centerPointId/radiusPointId - lets
  /// the local solver rebuild the Trammel of Archimedes construction
  /// directly, no second lookup back to the Ellipse entity needed.
  final String centerPointId;
  final String majorPointId;
  final String minorPointId;

  const PointOnEllipseConstraintDto({
    required super.id,
    super.label,
    required this.pointId,
    required this.ellipseId,
    required this.centerPointId,
    required this.majorPointId,
    required this.minorPointId,
  });

  factory PointOnEllipseConstraintDto.fromJson(Map<String, dynamic> json) => PointOnEllipseConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        pointId: json['point_id'] as String,
        ellipseId: json['ellipse_id'] as String,
        centerPointId: json['center_point_id'] as String,
        majorPointId: json['major_point_id'] as String,
        minorPointId: json['minor_point_id'] as String,
      );
}

/// The sketcher's "Fix" constraint - pins every one of [pointIds] to its own
/// current position, removing it from the solver's free unknowns. Created
/// against a single entity id (a Point, or any multi-Point entity - see
/// [SketchApiClient.createFixedConstraint]/backend `Sketch.add_fixed_
/// constraint`), but always reports back the *resolved* Point ids it
/// actually covers - [pointIds], not the entity id that was passed in - so
/// the client can drive drag-exclusion/locked styling directly from this
/// list without re-resolving the entity itself.
class FixedConstraintDto extends ConstraintDto {
  final List<String> pointIds;

  const FixedConstraintDto({
    required super.id,
    super.label,
    required this.pointIds,
  });

  factory FixedConstraintDto.fromJson(Map<String, dynamic> json) => FixedConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        pointIds: (json['point_ids'] as List<dynamic>).cast<String>(),
      );
}

/// Bug report 2026-11-18 part D: an Arc's length (the backend's `ArcLengthConstraint`): the radius times the counter-clockwise sweep
/// from [startPointId] to [endPointId] about [centerPointId]. The Point ids are the Arc's own, captured when it was made.
class ArcLengthConstraintDto extends ConstraintDto {
  final String arcId;
  final String centerPointId;
  final String startPointId;
  final String endPointId;
  final double length;

  const ArcLengthConstraintDto({
    required super.id,
    super.label,
    required this.arcId,
    required this.centerPointId,
    required this.startPointId,
    required this.endPointId,
    required this.length,
  });

  factory ArcLengthConstraintDto.fromJson(Map<String, dynamic> json) => ArcLengthConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        arcId: json['arc_id'] as String,
        centerPointId: json['center_point_id'] as String,
        startPointId: json['start_point_id'] as String,
        endPointId: json['end_point_id'] as String,
        length: (json['length'] as num).toDouble(),
      );
}

/// Bug report 2026-11-18 part D: a Line's angle to the horizontal (the backend's `HorizontalAngleConstraint`). [quadrant] bit 0 picks
/// the end it is drawn at (clear: the start, the ray running to the end; set: the end, running back to the start), bit 1 the horizontal
/// ray (+x or -x); the value is the angle between those two rays. Null: the backend's nearest-side rule.
class HorizontalAngleConstraintDto extends ConstraintDto {
  final String lineId;
  final String lineStartId;
  final String lineEndId;
  final double angleDegrees;
  final int? quadrant;

  const HorizontalAngleConstraintDto({
    required super.id,
    super.label,
    required this.lineId,
    required this.lineStartId,
    required this.lineEndId,
    required this.angleDegrees,
    this.quadrant,
  });

  factory HorizontalAngleConstraintDto.fromJson(Map<String, dynamic> json) => HorizontalAngleConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        lineId: json['line_id'] as String,
        lineStartId: json['line_start_id'] as String,
        lineEndId: json['line_end_id'] as String,
        angleDegrees: (json['angle_degrees'] as num).toDouble(),
        quadrant: json['quadrant'] as int?,
      );
}

/// Bug report 2026-11-18 part D: the angle at [vertexPointId] between the rays to [point1Id] and [point2Id] (the backend's
/// `PointAngleConstraint`). [quadrant] bit 0 flips the ray to [point1Id], bit 1 the ray to [point2Id]; null: the nearest-side rule.
class PointAngleConstraintDto extends ConstraintDto {
  final String vertexPointId;
  final String point1Id;
  final String point2Id;
  final double angleDegrees;
  final int? quadrant;

  const PointAngleConstraintDto({
    required super.id,
    super.label,
    required this.vertexPointId,
    required this.point1Id,
    required this.point2Id,
    required this.angleDegrees,
    this.quadrant,
  });

  factory PointAngleConstraintDto.fromJson(Map<String, dynamic> json) => PointAngleConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        vertexPointId: json['vertex_point_id'] as String,
        point1Id: json['point1_id'] as String,
        point2Id: json['point2_id'] as String,
        angleDegrees: (json['angle_degrees'] as num).toDouble(),
        quadrant: json['quadrant'] as int?,
      );
}

/// Bug report 2026-11-18 part D: the nearest ([side] "min") or farthest ("max") distance from [pointId] to a Circle or Arc (the
/// backend's `PointCircleDistanceConstraint`); [radiusPointId] is the rim Point carrying the radius (a Circle's radius Point, an Arc's
/// start).
class PointCircleDistanceConstraintDto extends ConstraintDto {
  final String pointId;
  final String circleOrArcId;
  final String centerPointId;
  final String radiusPointId;
  final double distance;
  final String side;

  const PointCircleDistanceConstraintDto({
    required super.id,
    super.label,
    required this.pointId,
    required this.circleOrArcId,
    required this.centerPointId,
    required this.radiusPointId,
    required this.distance,
    this.side = 'min',
  });

  factory PointCircleDistanceConstraintDto.fromJson(Map<String, dynamic> json) => PointCircleDistanceConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        pointId: json['point_id'] as String,
        circleOrArcId: json['circle_or_arc_id'] as String,
        centerPointId: json['center_point_id'] as String,
        radiusPointId: json['radius_point_id'] as String,
        distance: (json['distance'] as num).toDouble(),
        side: json['side'] as String? ?? 'min',
      );
}

/// Bug report 2026-11-18 part D: the gap ([side] "min") or overall size ("max") of two Circles / Arcs along their centre line (the
/// backend's `CircleCircleDistanceConstraint`). Each radius Point is the rim Point carrying that circle's radius.
class CircleCircleDistanceConstraintDto extends ConstraintDto {
  final String entity1Id;
  final String center1PointId;
  final String radius1PointId;
  final String entity2Id;
  final String center2PointId;
  final String radius2PointId;
  final double distance;
  final String side;

  const CircleCircleDistanceConstraintDto({
    required super.id,
    super.label,
    required this.entity1Id,
    required this.center1PointId,
    required this.radius1PointId,
    required this.entity2Id,
    required this.center2PointId,
    required this.radius2PointId,
    required this.distance,
    this.side = 'min',
  });

  factory CircleCircleDistanceConstraintDto.fromJson(Map<String, dynamic> json) => CircleCircleDistanceConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        entity1Id: json['entity1_id'] as String,
        center1PointId: json['center1_point_id'] as String,
        radius1PointId: json['radius1_point_id'] as String,
        entity2Id: json['entity2_id'] as String,
        center2PointId: json['center2_point_id'] as String,
        radius2PointId: json['radius2_point_id'] as String,
        distance: (json['distance'] as num).toDouble(),
        side: json['side'] as String? ?? 'min',
      );
}

/// Bug report 2026-11-18 part D: from a Line (its infinite extension) to a Circle's / Arc's tangent side ([side] "min") or far side
/// ("max"), square to the line (the backend's `LineCircleDistanceConstraint`).
class LineCircleDistanceConstraintDto extends ConstraintDto {
  final String lineId;
  final String lineStartId;
  final String lineEndId;
  final String circleOrArcId;
  final String centerPointId;
  final String radiusPointId;
  final double distance;
  final String side;

  const LineCircleDistanceConstraintDto({
    required super.id,
    super.label,
    required this.lineId,
    required this.lineStartId,
    required this.lineEndId,
    required this.circleOrArcId,
    required this.centerPointId,
    required this.radiusPointId,
    required this.distance,
    this.side = 'min',
  });

  factory LineCircleDistanceConstraintDto.fromJson(Map<String, dynamic> json) => LineCircleDistanceConstraintDto(
        id: json['id'] as String,
        label: DimensionLabelPlacement.fromJson(json['label']),
        lineId: json['line_id'] as String,
        lineStartId: json['line_start_id'] as String,
        lineEndId: json['line_end_id'] as String,
        circleOrArcId: json['circle_or_arc_id'] as String,
        centerPointId: json['center_point_id'] as String,
        radiusPointId: json['radius_point_id'] as String,
        distance: (json['distance'] as num).toDouble(),
        side: json['side'] as String? ?? 'min',
      );
}

class SolveResultDto {
  final bool converged;

  /// The backend's degrees-of-freedom count: exact (structural pins only: the origin, external references, Fixed points; never
  /// a request's anchors) unless [dofIsLowerBound]. With `freedom: false` it is py-slvs's raw count.
  final int dof;
  final String detail;

  /// True when [dof] is not exact (the analysis could not decide, or hit its probe cap): at least 1, and every Point that might
  /// move is in [freePointIds]. False from a backend that does not send it.
  final bool dofIsLowerBound;

  /// Every Point that can still move after this solve (backend `free_point_ids`; pinned Points are never in it). Null when
  /// the response carries no answer (the request opted out with `freedom: false`, or an older backend): the caller keeps its
  /// last answer.
  final List<String>? freePointIds;

  /// Phase 3 bug-fix round: py-slvs's own `Failed` constraint-handle list
  /// (see backend solver.py's `SolveResult.solver_reported_failed_
  /// constraint_ids` doc comment) - "tends to list every constraint in an
  /// inconsistent system rather than a single culprit", which is exactly
  /// why it's useful here: when [converged] is false, this is the closest
  /// thing to "which entities are actually responsible" the backend can
  /// offer, used to colour those entities red (a numeric conflict such as
  /// "these dimensions are geometrically impossible" is not something the
  /// freedom set can say).
  final List<String> solverReportedFailedConstraintIds;

  SolveResultDto({
    required this.converged,
    required this.dof,
    required this.detail,
    this.dofIsLowerBound = false,
    this.freePointIds,
    this.solverReportedFailedConstraintIds = const [],
  });

  factory SolveResultDto.fromJson(Map<String, dynamic> json) => SolveResultDto(
        converged: json['converged'] as bool,
        dof: json['dof'] as int,
        detail: json['detail'] as String,
        dofIsLowerBound: json['dof_is_lower_bound'] as bool? ?? false,
        freePointIds: (json['free_point_ids'] as List<dynamic>?)?.cast<String>(),
        solverReportedFailedConstraintIds:
            (json['solver_reported_failed_constraint_ids'] as List<dynamic>? ?? []).cast<String>(),
      );
}

/// One outer profile loop's ordered Point ids, plus the Point ids of every
/// hole (C1's `inner_loops`) nested inside it - recursive to match the
/// backend's `ProfileResponse` shape, though in practice only one level
/// deep is ever populated (a hole never itself carries holes - see
/// `ProfileStatus.INVALID_NESTING`). The sketch canvas's profile-area fill
/// unit: one filled polygon per [ProfileLoopDto], each hole punched out via
/// an even-odd sub-path (see `SketchCanvas._paintClosedProfileFill`).
class ProfileLoopDto {
  final List<String> pointIds;

  /// Prompt G: this loop's own Line/Circle entity ids (a Circle-only loop
  /// has exactly one, its own id - see the backend's `_circle_profile`) -
  /// needed to resolve "which loop does this tapped Sketch Line/Circle
  /// belong to" for the profile-picking flow's anchor-ref/whole-loop-
  /// highlight mechanism (see `PartScreen`'s new profile-picking state).
  /// Previously unparsed since nothing needed it before this prompt.
  final List<String> lineIds;
  final List<ProfileLoopDto> innerLoops;

  /// The pieces of a Text standing in this loop's holes (the middle of an "o" cut in a plate). They come with it, so
  /// they are filled like it and never offered as a choice of their own.
  final List<ProfileLoopDto> islands;

  /// Bug fix: a Text-contour loop (`app.sketch.profile._text_profile`) has
  /// no real Points to read `pointIds` from - the backend's own
  /// `ProfileResponse.text_vertices` carries this loop's tessellated
  /// (x, y) polygon (already placed in sketch-local space) instead, so the
  /// canvas can still recognize/fill it as a real closed loop rather than
  /// silently treating every Text loop as if it were degenerate (see
  /// [isTextLoop]/`SketchCanvas._profileLoopPath`). `null` for every
  /// non-Text loop.
  final List<(double, double)>? textVertices;

  ProfileLoopDto({
    required this.pointIds,
    this.lineIds = const [],
    this.innerLoops = const [],
    this.islands = const [],
    this.textVertices,
  });

  /// Whether this loop is a Text glyph contour rather than a Line/Circle/
  /// Ellipse-chain polygon - mirrors the backend's own
  /// `app.sketch.profile._is_text_profile` (both key off whether a
  /// tessellated-vertices fallback is present at all, since a Text loop's
  /// [pointIds] is always empty).
  bool get isTextLoop => textVertices != null;

  factory ProfileLoopDto.fromJson(Map<String, dynamic> json) => ProfileLoopDto(
        pointIds: (json['point_ids'] as List<dynamic>).cast<String>(),
        lineIds: (json['line_ids'] as List<dynamic>? ?? []).cast<String>(),
        innerLoops: (json['inner_loops'] as List<dynamic>? ?? [])
            .map((loop) => ProfileLoopDto.fromJson(loop as Map<String, dynamic>))
            .toList(),
        islands: (json['islands'] as List<dynamic>? ?? [])
            .map((loop) => ProfileLoopDto.fromJson(loop as Map<String, dynamic>))
            .toList(),
        textVertices:
            (json['text_vertices'] as List<dynamic>?)?.map(TextContourDto._point).toList(),
      );
}

/// Result of a Sketch's closed-Profile check. [status]/[detail] drive the
/// Extrude context-menu gate; [fillableLoops] drives the sketch canvas's
/// profile-area fill. [branchPointIds] (previously left unparsed - "isn't
/// needed by either consumer") now backs a diagnostic marker for the
/// `BRANCH` status: a Point used by 3+ non-construction entities, which is
/// exactly what silently defeats closed-loop detection at a spot that can
/// otherwise look closed on screen (see the bug report this was added for -
/// a spiral/nautilus-shaped sketch where an accidental Coincident tie
/// landed on an existing joint instead of the chain's one true open end).
class ProfileDetectionDto {
  static const String closedLoop = 'closed_loop';
  static const String multipleLoops = 'multiple_loops';
  static const String branch = 'branch';

  final String status;
  final String detail;

  /// Every outer profile loop this Sketch's closed-profile detection found,
  /// each already carrying its own holes (`ProfileLoopDto.innerLoops`) -
  /// one entry for `closed_loop` (C1's single nested profile), 2+ for
  /// `multiple_loops` (C2's MultiProfile), empty for every other status.
  final List<ProfileLoopDto> fillableLoops;

  /// Every Point id the backend's closed-loop detection found connected to
  /// 3+ non-construction Lines/Arcs/Splines - only populated for the
  /// `branch` status (see `app.sketch.profile.detect_profile`'s own
  /// `ProfileResult.branch_point_ids`).
  final List<String> branchPointIds;

  /// No closed profile, but exactly one open chain of lines / arcs: what a thin Extrude, Revolve or Sweep can use.
  final bool openChain;

  /// There is a closed profile and also an open line, which Extrude, Revolve and Sweep do not use (`docs/extrude-scope.md` D4).
  final bool openChainIgnored;

  ProfileDetectionDto({
    required this.status,
    required this.detail,
    this.fillableLoops = const [],
    this.branchPointIds = const [],
    this.openChain = false,
    this.openChainIgnored = false,
  });

  bool get isClosedLoop => status == closedLoop;

  /// Prompt C (C2): whether the backend would accept an Extrude created
  /// from this Sketch - `closed_loop` (a single nested profile, C1) or
  /// `multiple_loops` (a MultiProfile of disjoint outer profiles, C2) -
  /// matching `app.document.router._require_closed_sketch_feature`'s own
  /// gate exactly.
  bool get isExtrudable => status == closedLoop || status == multipleLoops;

  /// No closed profile, but one open line: what can be made from it is a wall along that line.
  bool get isOpenLineOnly => !isExtrudable && openChain;

  factory ProfileDetectionDto.fromJson(Map<String, dynamic> json) {
    final profile = json['profile'] as Map<String, dynamic>?;
    final loops = json['loops'] as List<dynamic>?;
    return ProfileDetectionDto(
      status: json['status'] as String,
      detail: json['detail'] as String,
      fillableLoops: profile != null
          ? [ProfileLoopDto.fromJson(profile)]
          : (loops ?? []).map((loop) => ProfileLoopDto.fromJson(loop as Map<String, dynamic>)).toList(),
      branchPointIds: (json['branch_point_ids'] as List<dynamic>? ?? []).cast<String>(),
      openChain: json['open_chain'] as bool? ?? false,
      openChainIgnored: json['open_chain_ignored'] as bool? ?? false,
    );
  }
}

/// Bundled result of `solveAndRefresh` (Phase 0 round-trip reduction) - the
/// same [SolveResultDto] plus every current [PointDto]/[ConstraintDto] and
/// the current [ProfileDetectionDto], in one response instead of the
/// separate `solve` + `listPoints` + `listConstraints` + `getProfile` calls
/// the common "just finished a mutation" case used to need.
/// DIDSA-VR plan, phase 3: a persistent REFERENCE (driven) dimension (the backend's `ReferenceDimensionResponse`): [kind] ("distance" | "horizontal" |
/// "vertical" | "radius" | "diameter" | "angle") of the entities in [refs] (`(type, id)` with type "point" | "line" | "circle" | "arc"), and its current [value]
/// (millimetres, degrees for an angle; null when the geometry has no such value). It measures, it never drives: the solver does not see it.
class ReferenceDimensionDto {
  final String id;
  final String kind;
  final List<(String, String)> refs;
  final double? value;

  ReferenceDimensionDto({required this.id, required this.kind, required this.refs, this.value});

  factory ReferenceDimensionDto.fromJson(Map<String, dynamic> json) => ReferenceDimensionDto(
        id: json['id'] as String,
        kind: json['kind'] as String,
        refs: [
          for (final r in json['refs'] as List<dynamic>) ((r as Map<String, dynamic>)['type'] as String, r['id'] as String),
        ],
        value: (json['value'] as num?)?.toDouble(),
      );
}

/// Bug report 2026-12-16 W1 (linked offset): the wire counterpart to the backend's `OffsetGroupResponse` - one Offset whose members stay tied to their
/// sources by one signed [distance]. [sourceEntityIds] and [offsetEntityIds] are aligned (one source per member); [side] holds one sign per member (a
/// Slot's Arcs can sit at `-d` while its Lines sit at `+d`). [number] is the group's dimension number (`D`n, the dimensions' shared counter). The members
/// are ordinary Lines / Arcs / Circles; this record is all that links them.
class OffsetGroupDto {
  final String id;
  final int? number;
  final List<String> sourceEntityIds;
  final List<String> offsetEntityIds;
  final double distance;
  final List<int> side;
  final List<String> tangentPointIds;

  const OffsetGroupDto({
    required this.id,
    this.number,
    required this.sourceEntityIds,
    required this.offsetEntityIds,
    required this.distance,
    this.side = const [],
    this.tangentPointIds = const [],
  });

  factory OffsetGroupDto.fromJson(Map<String, dynamic> json) => OffsetGroupDto(
        id: json['id'] as String,
        number: (json['number'] as num?)?.toInt(),
        sourceEntityIds: (json['source_entity_ids'] as List<dynamic>).cast<String>(),
        offsetEntityIds: (json['offset_entity_ids'] as List<dynamic>).cast<String>(),
        distance: (json['distance'] as num).toDouble(),
        side: [for (final s in (json['side'] as List<dynamic>? ?? const [])) (s as num).toInt()],
        tangentPointIds: (json['tangent_point_ids'] as List<dynamic>? ?? const []).cast<String>(),
      );

  /// The backend's own shape (and the native file's `offset_groups` entry), so a group can be written back as it was read.
  Map<String, dynamic> toJson() => {
        'id': id,
        if (number != null) 'number': number,
        'source_entity_ids': sourceEntityIds,
        'offset_entity_ids': offsetEntityIds,
        'distance': distance,
        'side': side,
        'tangent_point_ids': tangentPointIds,
      };

  OffsetGroupDto withDistance(double value) => OffsetGroupDto(
        id: id,
        number: number,
        sourceEntityIds: sourceEntityIds,
        offsetEntityIds: offsetEntityIds,
        distance: value,
        side: side,
        tangentPointIds: tangentPointIds,
      );

  @override
  bool operator ==(Object other) =>
      other is OffsetGroupDto &&
      other.id == id &&
      other.number == number &&
      other.distance == distance &&
      _listEquals(other.sourceEntityIds, sourceEntityIds) &&
      _listEquals(other.offsetEntityIds, offsetEntityIds) &&
      _listEquals(other.side, side) &&
      _listEquals(other.tangentPointIds, tangentPointIds);

  @override
  int get hashCode => Object.hash(id, number, distance, Object.hashAll(offsetEntityIds));

  static bool _listEquals<T>(List<T> a, List<T> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// The `offset_group` of an offset route's answer: null when the request was not linked (or from an older backend, which never sends one).
OffsetGroupDto? _offsetGroupOf(Map<String, dynamic> json) {
  final group = json['offset_group'];
  return group is Map<String, dynamic> ? OffsetGroupDto.fromJson(group) : null;
}

class SketchStateDto {
  final SolveResultDto solve;
  final List<PointDto> points;
  final List<ConstraintDto> constraints;
  final ProfileDetectionDto profile;

  /// The sketch's reference dimensions with their current values (empty from an older backend).
  final List<ReferenceDimensionDto> referenceDimensions;

  /// W1: the sketch's linked offset groups, each one dimension (empty from an older backend).
  final List<OffsetGroupDto> offsetGroups;

  SketchStateDto({
    required this.solve,
    required this.points,
    required this.constraints,
    required this.profile,
    this.referenceDimensions = const [],
    this.offsetGroups = const [],
  });

  factory SketchStateDto.fromJson(Map<String, dynamic> json) => SketchStateDto(
        solve: SolveResultDto.fromJson(json['solve'] as Map<String, dynamic>),
        points: (json['points'] as List<dynamic>)
            .map((p) => PointDto.fromJson(p as Map<String, dynamic>))
            .toList(),
        constraints: (json['constraints'] as List<dynamic>)
            .map((c) => ConstraintDto.fromJson(c as Map<String, dynamic>))
            .toList(),
        profile: ProfileDetectionDto.fromJson(json['profile'] as Map<String, dynamic>),
        referenceDimensions: (json['reference_dimensions'] as List<dynamic>? ?? const [])
            .map((d) => ReferenceDimensionDto.fromJson(d as Map<String, dynamic>))
            .toList(),
        offsetGroups: (json['offset_groups'] as List<dynamic>? ?? const [])
            .map((g) => OffsetGroupDto.fromJson(g as Map<String, dynamic>))
            .toList(),
      );
}

// --- Sketcher-roadmap Phase 7: 2D Pattern/Mirror ----------------------------

/// Mirrors the backend's `SketchPatternDirectionSchema` - exactly one of
/// [lineId] (an existing Line in this same Sketch) or [fixedAxis] ("x"/"y").
class SketchPatternDirectionDto {
  final String? lineId;
  final String? fixedAxis;

  const SketchPatternDirectionDto.line(this.lineId) : fixedAxis = null;
  const SketchPatternDirectionDto.fixedAxis(this.fixedAxis) : lineId = null;

  factory SketchPatternDirectionDto.fromJson(Map<String, dynamic> json) => json['line_id'] != null
      ? SketchPatternDirectionDto.line(json['line_id'] as String)
      : SketchPatternDirectionDto.fixedAxis(json['fixed_axis'] as String?);

  Map<String, dynamic> toJson() => {'line_id': lineId, 'fixed_axis': fixedAxis};
}

class SketchPatternInstanceDto {
  final String id;
  final List<String> sourceEntityIds;
  final SketchPatternDirectionDto direction1;
  final int count1;
  final double spacing1;
  final bool reverse1;
  final SketchPatternDirectionDto? direction2;
  final int count2;
  final double spacing2;
  final bool reverse2;

  SketchPatternInstanceDto({
    required this.id,
    required this.sourceEntityIds,
    required this.direction1,
    required this.count1,
    required this.spacing1,
    this.reverse1 = false,
    this.direction2,
    this.count2 = 1,
    this.spacing2 = 0.0,
    this.reverse2 = false,
  });

  factory SketchPatternInstanceDto.fromJson(Map<String, dynamic> json) => SketchPatternInstanceDto(
        id: json['id'] as String,
        sourceEntityIds: (json['source_entity_ids'] as List<dynamic>).map((e) => e as String).toList(),
        direction1: SketchPatternDirectionDto.fromJson(json['direction_1'] as Map<String, dynamic>),
        count1: json['count_1'] as int,
        spacing1: (json['spacing_1'] as num).toDouble(),
        reverse1: json['reverse_1'] as bool? ?? false,
        direction2: json['direction_2'] != null
            ? SketchPatternDirectionDto.fromJson(json['direction_2'] as Map<String, dynamic>)
            : null,
        count2: json['count_2'] as int? ?? 1,
        spacing2: (json['spacing_2'] as num?)?.toDouble() ?? 0.0,
        reverse2: json['reverse_2'] as bool? ?? false,
      );
}

class SketchMirrorInstanceDto {
  final String id;
  final List<String> sourceEntityIds;
  final String mirrorLineId;

  SketchMirrorInstanceDto({required this.id, required this.sourceEntityIds, required this.mirrorLineId});

  factory SketchMirrorInstanceDto.fromJson(Map<String, dynamic> json) => SketchMirrorInstanceDto(
        id: json['id'] as String,
        sourceEntityIds: (json['source_entity_ids'] as List<dynamic>).map((e) => e as String).toList(),
        mirrorLineId: json['mirror_line_id'] as String,
      );
}

/// What `POST .../points/merge` did: [keptId] stayed, [absorbedIds] are gone (their references moved to [keptId]). [before] is the whole sketch before the
/// merge as the JSON *text* the server sent: pass it back unchanged to [SketchApiClient.restoreSketchState] to undo.
class MergePointsResult {
  final String keptId;
  final List<String> absorbedIds;
  final List<String> droppedConstraintIds;
  final bool converged;
  final String before;

  const MergePointsResult({
    required this.keptId,
    required this.absorbedIds,
    required this.droppedConstraintIds,
    required this.converged,
    required this.before,
  });

  factory MergePointsResult.fromJson(Map<String, dynamic> json) => MergePointsResult(
        keptId: json['kept_id'] as String,
        absorbedIds: (json['absorbed_ids'] as List<dynamic>).cast<String>(),
        droppedConstraintIds: (json['dropped_constraint_ids'] as List<dynamic>).cast<String>(),
        converged: json['converged'] as bool,
        before: json['before'] as String,
      );
}

/// Thin wrapper over the backend's `/sketch` REST API. Knows nothing about
/// UI/cursor state - it only translates Dart calls into the HTTP contract
/// defined by backend/app/sketch/router.py and schemas.py.
class SketchApiClient {
  final http.Client _httpClient;

  SketchApiClient({http.Client? httpClient}) : _httpClient = httpClient ?? http.Client();

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        'X-API-Key': ApiConfig.apiKey,
        'X-Document-Session': ApiConfig.sessionId,
      };

  Uri _uri(String path) => Uri.parse('${ApiConfig.baseUrl}$path');

  Future<T> _send<T>(
    Future<http.Response> Function() request,
    T Function(dynamic decodedBody) onSuccess,
  ) async {
    http.Response response;
    try {
      response = await request().timeout(ApiConfig.requestTimeout);
    } on Exception catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final detail = _structuredDetailOf(response);
      throw ApiException(
        'Server returned ${response.statusCode}: ${_detailOf(response)}',
        statusCode: response.statusCode,
        detailType: detail?['type'] is String ? detail!['type'] as String : null,
        detailKind: detail?['kind'] is String ? detail!['kind'] as String : null,
        detail: detail,
      );
    }
    return decodeOrUnreadable(response.body, (decoded) {
      _noteNames(decoded);
      return onSuccess(decoded);
    }, name: 'SketchApiClient', statusCode: response.statusCode);
  }

  /// Parity follow-ups F4 / A1: the backend numbers every point, entity, constraint and reference dimension of a sketch (`Line 3`, `Point 12`, `D4`,
  /// `Coincident 2`; the number is kept for good and a delete leaves the others alone). Every response carries `number` beside `id`, so this notes them
  /// as they go by, whichever call brought them: [numberOf] is what [SketchController.selectionLabel] reads. Empty against an older backend, and then
  /// the controller falls back to its own position rule.
  final Map<String, int> _numbers = {};

  /// How the user reads each dimension (the label record's `show`: "radius" / "diameter" / "semi" / "full"), noted the same way (F4, decision 10).
  final Map<String, String> _shows = {};

  /// The backend's number of the point / entity / constraint / reference dimension [id], or null when it has not been seen (an older backend, an
  /// id from another sketch, the origin Point).
  int? numberOf(String id) => _numbers[id];

  /// The saved radius / diameter / semi / full choice of the dimension [id], or null when none is saved.
  String? showOf(String id) => _shows[id];

  /// Forgets what [_noteNames] saw (a test, or a new session).
  void clearNames() {
    _numbers.clear();
    _shows.clear();
  }

  void _noteNames(Object? node) {
    if (node is List) {
      for (final item in node) {
        _noteNames(item);
      }
    } else if (node is Map) {
      final id = node['id'];
      if (id is String) {
        final number = node['number'];
        if (number is int) _numbers[id] = number;
        final label = node['label'];
        if (label is Map) {
          final show = label['show'];
          if (show is String) _shows[id] = show;
        }
      }
      for (final value in node.values) {
        if (value is Map || value is List) _noteNames(value);
      }
    }
  }

  /// The answer's `detail` when it is an object (a structured refusal), else null.
  Map<String, dynamic>? _structuredDetailOf(http.Response response) {
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic> && decoded['detail'] is Map<String, dynamic>) {
        return decoded['detail'] as Map<String, dynamic>;
      }
    } catch (_) {
      // Not JSON.
    }
    return null;
  }

  /// FastAPI's HTTPException responses are `{"detail": "..."}` - extracting
  /// that gives a much more useful [ApiException] message (e.g. the actual
  /// reason a Point delete was rejected) than the raw response body.
  String _detailOf(http.Response response) {
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic> && decoded['detail'] is String) {
        return decoded['detail'] as String;
      }
      // A structured refusal (a Point merge's `merge_refused`): the words meant for the user.
      if (decoded is Map<String, dynamic> && decoded['detail'] is Map<String, dynamic>) {
        final message = (decoded['detail'] as Map<String, dynamic>)['message'];
        if (message is String) return message;
      }
    } catch (_) {
      // Not JSON (or no `detail` field) - fall through to the raw body.
    }
    return response.body;
  }

  Future<SketchDto> createSketch({String plane = 'XY', bool flip = false, int rotationQuarterTurns = 0}) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches'),
              headers: _headers,
              body: jsonEncode({
                'plane': plane,
                'flip': flip,
                'rotation_quarter_turns': rotationQuarterTurns,
              }),
            ),
        (body) => SketchDto.fromJson(body as Map<String, dynamic>),
      );

  Future<SketchDto> getSketch(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId'), headers: _headers),
        (body) => SketchDto.fromJson(body as Map<String, dynamic>),
      );

  /// Standalone "2D Drawing" tool save: [sketchId]'s own full state as a
  /// plain JSON object, for the caller to write straight to a local file -
  /// see the backend's `app.sketch.router.export_sketch`/`app.document.
  /// native_format.sketch_to_dict` for the exact shape (points/entities/
  /// constraints/external_references, the same per-Sketch shape the
  /// Part-level native file format already uses for a Sketch that belongs
  /// to a SketchFeature).
  Future<Map<String, dynamic>> exportSketch(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/export'), headers: _headers),
        (body) => body as Map<String, dynamic>,
      );

  /// [exportSketch]'s inverse: creates a brand-new Sketch from a
  /// previously-exported [data], always under a fresh id (never the id the
  /// file happened to carry) - see the backend's `import_sketch` doc
  /// comment for why. Throws [ApiException] (422) for a malformed file.
  Future<SketchDto> importSketch(Map<String, dynamic> data) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/import'),
              headers: _headers,
              body: jsonEncode(data),
            ),
        (body) => SketchDto.fromJson(body as Map<String, dynamic>),
      );

  /// Merges two or more Points into one (`POST .../points/merge`), [pointIds] in selection order. The server picks the Point that stays (see
  /// [MergePointsResult.keptId]); a refusal is an [ApiException] (400) whose message is the reason in plain words.
  Future<MergePointsResult> mergePoints(String sketchId, List<String> pointIds) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/points/merge'),
              headers: _headers,
              body: jsonEncode({'point_ids': pointIds}),
            ),
        (body) => MergePointsResult.fromJson(body as Map<String, dynamic>),
      );

  /// Puts the whole sketch back as it was (`PUT .../state`), in place and under the same id: the undo of a Point merge. [snapshot] is
  /// [MergePointsResult.before], sent as the exact text the server gave (not parsed and re-encoded).
  Future<void> restoreSketchState(String sketchId, String snapshot) => _send(
        () => _httpClient.put(
              _uri('/sketch/sketches/$sketchId/state'),
              headers: _headers,
              body: snapshot,
            ),
        (_) {},
      );

  /// Sketcher-roadmap Phase 5's retrospective-redefine entry point - both
  /// fields required together, mirroring the backend's own
  /// `SketchOrientationUpdate` (see that class's own doc comment for why
  /// this isn't independently-optional like most other PATCH bodies here).
  Future<SketchDto> updateSketchOrientation(String sketchId, {required bool flip, required int rotationQuarterTurns}) =>
      _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/orientation'),
              headers: _headers,
              body: jsonEncode({'flip': flip, 'rotation_quarter_turns': rotationQuarterTurns}),
            ),
        (body) => SketchDto.fromJson(body as Map<String, dynamic>),
      );

  Future<PointDto> createPoint(String sketchId, double x, double y, {int? number}) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/points'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 'x': x, 'y': y}),
            ),
        (body) => PointDto.fromJson(body as Map<String, dynamic>),
      );

  Future<PointDto> getPoint(String sketchId, String pointId) => _send(
        () => _httpClient.get(
              _uri('/sketch/sketches/$sketchId/points/$pointId'),
              headers: _headers,
            ),
        (body) => PointDto.fromJson(body as Map<String, dynamic>),
      );

  /// Sketcher-roadmap Phase 4.3 v1: materializes a Body vertex (from the
  /// same Part this Sketch's own SketchFeature - [sketchFeatureId] - lives
  /// in) as a real Point in this Sketch, so it can be dimensioned against
  /// exactly like any other Point from here on - see the backend's
  /// `app.document.router.create_external_vertex_reference` doc comment.
  /// Lives on this client (not `DocumentApiClient`) purely so
  /// [SketchController] doesn't need a second API client threaded through
  /// it just for this one call - `_uri` takes a full path regardless of
  /// which router it happens to hit.
  Future<PointDto> createExternalVertexReference(
    String partId,
    String sketchFeatureId,
    String bodyId,
    int vertexIndex,
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/features/sketch/$sketchFeatureId/external-references'),
              headers: _headers,
              body: jsonEncode({'body_id': bodyId, 'vertex_index': vertexIndex}),
            ),
        (body) => PointDto.fromJson(body as Map<String, dynamic>),
      );

  /// How many external references (Points pinned to the part's own vertices, edges and circle centres) the Sketch Feature [sketchFeatureId] holds: the Pick origin
  /// step warns about a Sketch that has any (they stay put in the world when the origin moves). 0 when the list cannot be read.
  Future<int> countExternalReferences(String partId, String sketchFeatureId) async {
    try {
      return await _send(
        () => _httpClient.get(
              _uri('/document/parts/$partId/features/sketch/$sketchFeatureId/external-references'),
              headers: _headers,
            ),
        (body) => (body as List).length,
      );
    } catch (_) {
      return 0;
    }
  }

  /// Sketcher-roadmap Phase 4.3 v2: [createExternalVertexReference]'s
  /// edge-shaped sibling - materializes a whole Body edge as a real,
  /// pinned Line (via two external-reference Points, see the backend's
  /// `create_external_edge_reference` doc comment) rather than a single
  /// Point.
  Future<ExternalEdgeReferenceDto> createExternalEdgeReference(
    String partId,
    String sketchFeatureId,
    String bodyId,
    int edgeIndex,
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/features/sketch/$sketchFeatureId/external-references/edge'),
              headers: _headers,
              body: jsonEncode({'body_id': bodyId, 'edge_index': edgeIndex}),
            ),
        (body) => ExternalEdgeReferenceDto.fromJson(body as Map<String, dynamic>),
      );

  /// Reference-identity overhaul: the health of every external reference of this Sketch (after a fresh refresh on the backend) - which Points are
  /// lost / potentially moved and why. See [ExternalReferenceStatusDto].
  Future<List<ExternalReferenceStatusDto>> listExternalReferences(String partId, String sketchFeatureId) => _send(
        () => _httpClient.get(
              _uri('/document/parts/$partId/features/sketch/$sketchFeatureId/external-references'),
              headers: _headers,
            ),
        (body) => (body as List).map((e) => ExternalReferenceStatusDto.fromJson(e as Map<String, dynamic>)).toList(),
      );

  /// Reference-identity overhaul: points the existing external-reference Point [pointId] at a different Body vertex ([vertexIndex]) - or, for a circle-centre
  /// reference, a different circular edge ([edgeIndex]) - the replacement the user picked for a lost or potentially-moved reference. The Point keeps its id
  /// and everything built on it.
  Future<PointDto> reattachExternalReference(
    String partId,
    String sketchFeatureId,
    String pointId,
    String bodyId, {
    int? vertexIndex,
    int? edgeIndex,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/features/sketch/$sketchFeatureId/external-references/$pointId/reattach'),
              headers: _headers,
              body: jsonEncode({
                'body_id': bodyId,
                if (vertexIndex != null) 'vertex_index': vertexIndex,
                if (edgeIndex != null) 'edge_index': edgeIndex,
              }),
            ),
        (body) => PointDto.fromJson(body as Map<String, dynamic>),
      );

  /// Reference-identity overhaul: "yes, that is the right vertex" for a potentially-moved reference - the backend re-captures its signature.
  Future<PointDto> confirmExternalReference(String partId, String sketchFeatureId, String pointId) => _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/features/sketch/$sketchFeatureId/external-references/$pointId/confirm'),
              headers: _headers,
            ),
        (body) => PointDto.fromJson(body as Map<String, dynamic>),
      );

  /// Sketcher-roadmap Phase 9 v2 (Convert Entities): [createExternalVertexReference]'s
  /// sibling for real (non-construction) geometry - materializes a Body
  /// vertex as a real, associative Point meant to participate in ordinary
  /// sketch geometry (profile detection, Extrude), not a dimensioning-only
  /// reference. See the backend's `app.document.router.convert_body_vertex`
  /// doc comment for what "associative" means here.
  Future<PointDto> convertBodyVertex(
    String partId,
    String sketchFeatureId,
    String bodyId,
    int vertexIndex, {
    bool reference = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/features/sketch/$sketchFeatureId/convert-entities/vertex'),
              headers: _headers,
              body: jsonEncode({'body_id': bodyId, 'vertex_index': vertexIndex, if (reference) 'reference': true}),
            ),
        (body) => PointDto.fromJson(body as Map<String, dynamic>),
      );

  /// [convertBodyVertex]'s edge-shaped sibling - materializes a Body edge
  /// as either a Line (the original v1 chord) or a real Arc (on-device
  /// feedback: "when I offset a curved edge it creates a straight line" -
  /// see the backend's `app.document.router.convert_body_edge` doc comment
  /// for the coplanar-circular-edge detection this added, and its own v1
  /// limits). [ConvertEdgeResultDto] carries either, never
  /// [ExternalEdgeReferenceDto]'s old fixed "always a Line" shape.
  ///
  /// [construction] defaults to `false` (Convert Entities' own real,
  /// extrude-participating copy, unchanged) - on-device feedback ("when
  /// offsetting an edge, a line or curve is created on the edge - these
  /// lines should be construction"): [SketchController.pickBodyEdgeForOffset]
  /// passes `true` instead, since that seed is only ever a reference for
  /// the offset distance to measure from, never its own profile boundary.
  Future<ConvertEdgeResultDto> convertBodyEdge(
    String partId,
    String sketchFeatureId,
    String bodyId,
    int edgeIndex, {
    bool construction = false,
    bool reference = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/features/sketch/$sketchFeatureId/convert-entities/edge'),
              headers: _headers,
              body: jsonEncode({
                'body_id': bodyId,
                'edge_index': edgeIndex,
                'construction': construction,
                if (reference) 'reference': true,
              }),
            ),
        (body) => ConvertEdgeResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// Bug report 2026-11-18 part C2: converts another sketch's entities into this one, projected square onto its plane, each following its source
  /// (`POST .../convert-entities/sketch`). [sourceSketchFeatureId] must be earlier in the feature tree than [sketchFeatureId] (a later one is a 422,
  /// `source_after_sketch`). [entityIds] picks some (entity or loose-point ids of the source); null converts the whole sketch, its construction
  /// geometry only with [includeConstruction]. [construction] / [reference] are as on [convertBodyEdge]. Text is skipped (listed in the answer).
  Future<ConvertSketchResultDto> convertSketchEntities(
    String partId,
    String sketchFeatureId,
    String sourceSketchFeatureId, {
    List<String>? entityIds,
    bool construction = false,
    bool reference = false,
    bool includeConstruction = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/features/sketch/$sketchFeatureId/convert-entities/sketch'),
              headers: _headers,
              body: jsonEncode({
                'source_sketch_feature_id': sourceSketchFeatureId,
                if (entityIds != null) 'entity_ids': entityIds,
                'construction': construction,
                if (reference) 'reference': true,
                if (includeConstruction) 'include_construction': true,
              }),
            ),
        (body) => ConvertSketchResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// DIDSA-VR plan, phase 2.2: a FACE of the part as something to dimension to (see the backend's `convert_body_face`): a flat face square to the sketch plane
  /// becomes a pinned line, a round face whose axis is square to it a live centre. Idempotent. A face that is neither is a 422 (`face_not_perpendicular`, ...).
  Future<ConvertFaceResultDto> convertBodyFace(
    String partId,
    String sketchFeatureId,
    String bodyId,
    int faceIndex, {
    bool construction = true,
    bool reference = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/document/parts/$partId/features/sketch/$sketchFeatureId/convert-entities/face'),
              headers: _headers,
              body: jsonEncode({
                'body_id': bodyId,
                'face_index': faceIndex,
                'construction': construction,
                if (reference) 'reference': true,
              }),
            ),
        (body) => ConvertFaceResultDto.fromJson(body as Map<String, dynamic>),
      );

  Future<List<PointDto>> listPoints(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/points'), headers: _headers),
        (body) => (body as List)
            .map((e) => PointDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<List<LineDto>> listLines(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/lines'), headers: _headers),
        (body) => (body as List)
            .map((e) => LineDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<List<CircleDto>> listCircles(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/circles'), headers: _headers),
        (body) => (body as List)
            .map((e) => CircleDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<List<ArcDto>> listArcs(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/arcs'), headers: _headers),
        (body) => (body as List)
            .map((e) => ArcDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<List<EllipseDto>> listEllipses(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/ellipses'), headers: _headers),
        (body) => (body as List)
            .map((e) => EllipseDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<List<EllipseArcDto>> listEllipseArcs(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/ellipse-arcs'), headers: _headers),
        (body) => (body as List)
            .map((e) => EllipseArcDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<List<PolygonDto>> listPolygons(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/polygons'), headers: _headers),
        (body) => (body as List)
            .map((e) => PolygonDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<List<SlotDto>> listSlots(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/slots'), headers: _headers),
        (body) => (body as List)
            .map((e) => SlotDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<List<RectangleDto>> listRectangles(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/rectangles'), headers: _headers),
        (body) => (body as List)
            .map((e) => RectangleDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<List<SplineDto>> listSplines(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/splines'), headers: _headers),
        (body) => (body as List)
            .map((e) => SplineDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<List<TextDto>> listTexts(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/texts'), headers: _headers),
        (body) => (body as List).map((e) => TextDto.fromJson(e as Map<String, dynamic>)).toList(),
      );

  /// The fonts a Text can have, in the order to show them.
  Future<List<TextFontDto>> listTextFonts() => _send(
        () => _httpClient.get(_uri('/sketch/text-fonts'), headers: _headers),
        (body) => (body as List).map((e) => TextFontDto.fromJson(e as Map<String, dynamic>)).toList(),
      );

  /// A saved Text's outline and box, placed and turned (see [TextPreviewDto]) - fetched once per change of the Text and cached
  /// client-side (see `SketchTextView`), never polled.
  Future<TextPreviewDto> getTextPreview(String sketchId, String textId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/texts/$textId/preview'), headers: _headers),
        (body) => TextPreviewDto.fromJson(body as Map<String, dynamic>),
      );

  /// What [getTextPreview] would answer for a Text made with these fields. Saves nothing. [number] lets characters no font has
  /// through (the server's rule for a text brought back as it was).
  Future<TextPreviewDto> previewText(String sketchId, String anchorPointId, TextFields fields, {bool construction = false, int? number}) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/texts/preview'),
              headers: _headers,
              body: jsonEncode({
                if (number != null) 'number': number,
                ...fields.toJson(),
                'anchor_point_id': anchorPointId,
                'construction': construction,
              }),
            ),
        (body) => TextPreviewDto.fromJson(body as Map<String, dynamic>),
      );

  Future<LineDto> createLine(
    String sketchId,
    String startPointId,
    String endPointId, {int? number, 
    bool construction = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/lines'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'start_point_id': startPointId,
                'end_point_id': endPointId,
                'construction': construction,
              }),
            ),
        (body) => LineDto.fromJson(body as Map<String, dynamic>),
      );

  Future<CircleDto> createCircle(
    String sketchId,
    String centerPointId,
    String radiusPointId, {int? number, 
    bool construction = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/circles'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'center_point_id': centerPointId,
                'radius_point_id': radiusPointId,
                'construction': construction,
              }),
            ),
        (body) => CircleDto.fromJson(body as Map<String, dynamic>),
      );

  /// The centre-point circle tool's own mode (see the backend's
  /// `Sketch.add_circle` doc comment): no radius Point id at all, just a
  /// bare [radius] - the backend creates the radius-defining Point as the
  /// circle's own north cardinal point directly (vertically above centre,
  /// real Distance constraint), not a fifth, separately-floating Point, so
  /// with the centre grounded a single dimension is enough to fully
  /// constrain the circle.
  Future<CircleDto> createCircleWithVerticalRadius(
    String sketchId,
    String centerPointId,
    double radius, {
    bool construction = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/circles'),
              headers: _headers,
              body: jsonEncode({
                'center_point_id': centerPointId,
                'radius': radius,
                'construction': construction,
              }),
            ),
        (body) => CircleDto.fromJson(body as Map<String, dynamic>),
      );

  Future<ArcDto> createArc(
    String sketchId,
    String centerPointId,
    String startPointId,
    String endPointId, {int? number, 
    bool construction = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/arcs'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'center_point_id': centerPointId,
                'start_point_id': startPointId,
                'end_point_id': endPointId,
                'construction': construction,
              }),
            ),
        (body) => ArcDto.fromJson(body as Map<String, dynamic>),
      );

  /// Always creates from an existing major-axis Point (mirrors how the
  /// client creates Circle/Arc: the major-axis Point is placed as a real
  /// Point first, never via the backend's alternate major_radius+angle
  /// creation path).
  Future<EllipseDto> createEllipse(
    String sketchId,
    String centerPointId,
    String majorPointId,
    double minorRadius, {int? number, 
    bool construction = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/ellipses'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'center_point_id': centerPointId,
                'major_point_id': majorPointId,
                'minor_radius': minorRadius,
                'construction': construction,
              }),
            ),
        (body) => EllipseDto.fromJson(body as Map<String, dynamic>),
      );

  /// Always creates from an existing centre Point and an existing major-
  /// axis Point (mirrors [createEllipse]'s own existing-point-only
  /// creation path) - [startAngle]/[endAngle] are radians in the ellipse's
  /// own parametric frame (see the backend's `app.sketch.models.
  /// EllipseArc.local_angle` docstring), never stored server-side, only
  /// used to place the new start/end Points exactly on the curve.
  Future<EllipseArcDto> createEllipseArc(
    String sketchId,
    String centerPointId,
    String majorPointId,
    double minorRadius,
    double startAngle,
    double endAngle, {int? number, 
    bool construction = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/ellipse-arcs'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'center_point_id': centerPointId,
                'major_point_id': majorPointId,
                'minor_radius': minorRadius,
                'start_angle': startAngle,
                'end_angle': endAngle,
                'construction': construction,
              }),
            ),
        (body) => EllipseArcDto.fromJson(body as Map<String, dynamic>),
      );

  /// Always creates from an existing center Point and an existing first-
  /// vertex Point (mirrors how the client creates Circle/Arc/Ellipse) -
  /// server-side, `Sketch.add_polygon` creates every other vertex, the
  /// edge Lines, and the whole radius/equal-radius/equal-length/angle
  /// constraint chain atomically, returning it all in the response. Bug
  /// fix: replaces the old client-orchestrated multi-call sequence (create
  /// each vertex Point, each Line, each constraint one at a time).
  Future<PolygonDto> createPolygon(
    String sketchId,
    String centerPointId,
    String firstVertexPointId,
    int sides, {int? number, 
    bool construction = false,
    bool referenceCircles = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/polygons'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'center_point_id': centerPointId,
                'first_vertex_point_id': firstVertexPointId,
                'sides': sides,
                'construction': construction,
                'reference_circles': referenceCircles,
              }),
            ),
        (body) => PolygonDto.fromJson(body as Map<String, dynamic>),
      );

  /// Always creates from two existing centre Points and a radius (mirrors
  /// how the client creates Circle/Arc/Ellipse/Polygon) - server-side,
  /// `Sketch.add_slot` creates both end-cap Arcs, both straight Lines, the
  /// construction centreline, and the whole radius/equal-radius/tangent
  /// constraint chain atomically, returning it all in the response. Bug
  /// fix: replaces the old client-orchestrated ~8-call sequence (create
  /// each corner Point, each Line/Arc, each constraint one at a time) -
  /// same "used to be a client-only shortcut" fix `createPolygon` already
  /// got.
  Future<SlotDto> createSlot(
    String sketchId,
    String center1PointId,
    String center2PointId,
    double radius, {int? number, 
    bool construction = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/slots'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'center1_point_id': center1PointId,
                'center2_point_id': center2PointId,
                'radius': radius,
                'construction': construction,
              }),
            ),
        (body) => SlotDto.fromJson(body as Map<String, dynamic>),
      );

  /// `Sketch.add_rectangle` creates all 4 edge Lines and the whole axis/
  /// midpoint constraint chain atomically from 4 already-resolved corner
  /// Points, returning it all in the response. Bug fix: replaces the old
  /// client-orchestrated up-to-10-call sequence (create each edge Line,
  /// each H/V or Perpendicular constraint, the diagonal, the centre Point,
  /// the AtMidpoint constraint, one at a time) - same "used to be a
  /// client-only shortcut" fix `createSlot`/`createPolygon` already got.
  Future<RectangleDto> createRectangle(
    String sketchId,
    List<String> cornerPointIds, {int? number, 
    bool axisAligned = true,
    bool construction = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/rectangles'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'corner_point_ids': cornerPointIds,
                'axis_aligned': axisAligned,
                'construction': construction,
              }),
            ),
        (body) => RectangleDto.fromJson(body as Map<String, dynamic>),
      );

  /// Always creates from through-points that already exist (mirrors how
  /// the client creates Circle/Arc/Ellipse) - server-side, `Sketch.
  /// add_spline` creates the control-handle Points and tangent
  /// constraints, returning them all in the response.
  Future<SplineDto> createSpline(String sketchId, List<String> throughPointIds, {int? number, bool construction = false}) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/splines'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'through_point_ids': throughPointIds,
                'construction': construction,
              }),
            ),
        (body) => SplineDto.fromJson(body as Map<String, dynamic>),
      );

  /// Always creates from an existing anchor Point (mirrors how the client creates every other entity here).
  Future<TextDto> createText(String sketchId, String anchorPointId, TextFields fields, {int? number, bool construction = false}) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/texts'),
              headers: _headers,
              body: jsonEncode({
                if (number != null) 'number': number,
                ...fields.toJson(),
                'anchor_point_id': anchorPointId,
                'construction': construction,
              }),
            ),
        (body) => TextDto.fromJson(body as Map<String, dynamic>),
      );

  /// Toggles a Line's construction flag (Make-Construction/Make-Solid) -
  /// `length` is left null since this call never needs to also resize the
  /// line (see backend LineUpdate, where both fields are independently
  /// optional).
  Future<LineDto> updateLine(String sketchId, String lineId, {bool? construction, double? length}) =>
      _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/lines/$lineId'),
              headers: _headers,
              body: jsonEncode({
                if (length != null) 'length': length,
                if (construction != null) 'construction': construction,
              }),
            ),
        (body) => LineDto.fromJson(body as Map<String, dynamic>),
      );

  /// Toggles a Circle's construction flag - mirrors [updateLine].
  Future<CircleDto> updateCircle(String sketchId, String circleId, {bool? construction}) => _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/circles/$circleId'),
              headers: _headers,
              body: jsonEncode({
                if (construction != null) 'construction': construction,
              }),
            ),
        (body) => CircleDto.fromJson(body as Map<String, dynamic>),
      );

  /// Toggles an Arc's construction flag - mirrors [updateCircle].
  Future<ArcDto> updateArc(String sketchId, String arcId, {bool? construction}) => _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/arcs/$arcId'),
              headers: _headers,
              body: jsonEncode({
                if (construction != null) 'construction': construction,
              }),
            ),
        (body) => ArcDto.fromJson(body as Map<String, dynamic>),
      );

  /// Toggles an Ellipse's construction flag - mirrors [updateArc]. There is
  /// no radius field here: like Circle/Arc, both of an Ellipse's radii are
  /// now driven by real DistanceConstraints (see the Ellipse class's own
  /// docstring) - resize either one via [updateConstraintValue] against
  /// its `major_constraint_id`/`minor_constraint_id` instead.
  Future<EllipseDto> updateEllipse(String sketchId, String ellipseId, {bool? construction}) => _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/ellipses/$ellipseId'),
              headers: _headers,
              body: jsonEncode({
                if (construction != null) 'construction': construction,
              }),
            ),
        (body) => EllipseDto.fromJson(body as Map<String, dynamic>),
      );

  Future<EllipseArcDto> updateEllipseArc(String sketchId, String ellipseArcId, {bool? construction}) => _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/ellipse-arcs/$ellipseArcId'),
              headers: _headers,
              body: jsonEncode({
                if (construction != null) 'construction': construction,
              }),
            ),
        (body) => EllipseArcDto.fromJson(body as Map<String, dynamic>),
      );

  /// Toggles a Polygon's construction flag - mirrors [updateArc]. There is
  /// no radius field here either: a Polygon's radius is driven by its own
  /// DistanceConstraint (see the backend's `Sketch.add_polygon`), resized
  /// via [updateConstraintValue] instead.
  Future<PolygonDto> updatePolygon(String sketchId, String polygonId, {bool? construction}) => _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/polygons/$polygonId'),
              headers: _headers,
              body: jsonEncode({
                if (construction != null) 'construction': construction,
              }),
            ),
        (body) => PolygonDto.fromJson(body as Map<String, dynamic>),
      );

  /// Toggles a Spline's construction flag - mirrors [updateArc]. There is
  /// no shape field here: a Spline's shape is driven entirely by its
  /// through-point/control-handle Points' own positions and its
  /// SplineTangentConstraints, not edited directly.
  Future<SplineDto> updateSpline(String sketchId, String splineId, {bool? construction}) => _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/splines/$splineId'),
              headers: _headers,
              body: jsonEncode({
                if (construction != null) 'construction': construction,
              }),
            ),
        (body) => SplineDto.fromJson(body as Map<String, dynamic>),
      );

  /// Updates a Text: [changes] holds the fields to set, named as in [TextFields.toJson]; the others are left as they are.
  Future<TextDto> updateText(String sketchId, String textId, {Map<String, Object> changes = const {}, bool? construction}) => _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/texts/$textId'),
              headers: _headers,
              body: jsonEncode({...changes, if (construction != null) 'construction': construction}),
            ),
        (body) => TextDto.fromJson(body as Map<String, dynamic>),
      );

  Future<void> deletePoint(String sketchId, String pointId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/points/$pointId'),
              headers: _headers,
            ),
        (_) {},
      );

  /// On-device feedback ("when deleting lines... I end up with floating,
  /// redundant points"): returns the ids of any of [lineId]'s own endpoint
  /// Points the backend auto-pruned because nothing else references them
  /// anymore (`Sketch._prune_orphaned_points`) - possibly empty. Callers
  /// should drop these from their own local cache too, and (for an undo-
  /// capable caller) capture their pre-delete state *before* calling this,
  /// same as the Line itself.
  Future<List<String>> deleteLine(String sketchId, String lineId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/lines/$lineId'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['pruned_point_ids'] as List<dynamic>)
            .map((e) => e as String)
            .toList(),
      );

  /// Sketcher-roadmap Phase 11: trims or extends [lineId] by moving
  /// [movedPointId] (one of its own two endpoints) to the nearest real
  /// intersection with another Line/Circle/Arc - see the backend's
  /// `Sketch.trim_or_extend_line` for the full selection rules (nearest
  /// candidate wins, shared endpoints split off a fresh Point rather than
  /// dragging unrelated geometry). A 422 means nothing was found to
  /// trim/extend to; a 400 covers the other rejections (non-endpoint point,
  /// Polygon-owned edge).
  Future<LineTrimResultDto> trimLine(String sketchId, String lineId, String movedPointId) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/lines/$lineId/trim'),
              headers: _headers,
              body: jsonEncode({'moved_point_id': movedPointId}),
            ),
        (body) => LineTrimResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// P37 (on-device feedback: "trim/extend should prioritize the part of
  /// the line clicked, it maybe the middle, eg. a line completely crossing
  /// through a circle"): see the backend's `Sketch.split_trim_line` for the
  /// full behaviour - splits [lineId] into two Lines around whichever
  /// segment [clickX]/[clickY] falls in, discarding that segment. Throws
  /// [ApiException] with `statusCode == 422` when the click isn't bracketed
  /// by two interior crossings - callers should catch specifically that and
  /// fall back to [trimLine] instead (see [SketchController._handleTrimTap]).
  Future<LineSplitTrimResultDto> splitTrimLine(String sketchId, String lineId, double clickX, double clickY) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/lines/$lineId/split-trim'),
              headers: _headers,
              body: jsonEncode({'click_x': clickX, 'click_y': clickY}),
            ),
        (body) => LineSplitTrimResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// P36 (on-device feedback: "trim/extend should work on circles curves
  /// and splines"): mirrors [trimLine] exactly, for an Arc's own start/end
  /// Point instead of a Line's - see the backend's `Sketch.
  /// trim_or_extend_arc`.
  Future<ArcTrimResultDto> trimArc(String sketchId, String arcId, String movedPointId) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/arcs/$arcId/trim'),
              headers: _headers,
              body: jsonEncode({'moved_point_id': movedPointId}),
            ),
        (body) => ArcTrimResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// P36: converts [circleId] into an Arc excluding whichever segment
  /// [clickX]/[clickY] falls on - see the backend's `Sketch.trim_circle`.
  /// A Circle has no "endpoint" to name (unlike [trimLine]/[trimArc]), so
  /// the click position alone determines the result. `prunedPointIds`
  /// (on-device feedback: "when... trimming[,] I end up with floating,
  /// redundant points") - the old Circle's own `radius_point_id`/
  /// `cardinal_point_ids` the new Arc never reuses, auto-removed
  /// server-side (`Sketch._prune_orphaned_points`) - see
  /// [CircleTrimResultDto]'s own doc comment.
  Future<CircleTrimResultDto> trimCircle(String sketchId, String circleId, double clickX, double clickY) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/circles/$circleId/trim'),
              headers: _headers,
              body: jsonEncode({'click_x': clickX, 'click_y': clickY}),
            ),
        (body) => CircleTrimResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// [trimCircle]'s Ellipse-shaped sibling: converts [ellipseId] into an
  /// EllipseArc excluding whichever segment [clickX]/[clickY] falls on -
  /// see the backend's `Sketch.trim_ellipse`. v1 scope: only trims against
  /// Line targets (see that method's own doc comment) - a 422 means fewer
  /// than 2 real crossings were found, not a client error.
  Future<EllipseTrimResultDto> trimEllipse(String sketchId, String ellipseId, double clickX, double clickY) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/ellipses/$ellipseId/trim'),
              headers: _headers,
              body: jsonEncode({'click_x': clickX, 'click_y': clickY}),
            ),
        (body) => EllipseTrimResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// Sketcher-roadmap Phase 9 v1 (Offset Entities): a new, real Line
  /// parallel to [lineId] - see the backend's `Sketch.offset_line` for the
  /// sign convention (positive = left of travel direction, negative =
  /// right) and v1's single-entity (no corner-join) scope. Reuses
  /// [ExternalEdgeReferenceDto] for the response - `OffsetLineResponse`'s
  /// wire shape (`line`/`start_point`/`end_point`) is identical.
  Future<OffsetLineResultDto> offsetLine(String sketchId, String lineId, double distance, {bool linked = true}) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/lines/$lineId/offset'),
              headers: _headers,
              body: jsonEncode({'distance': distance, 'linked': linked}),
            ),
        (body) => OffsetLineResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// Offset Entities' Circle-shaped sibling to [offsetLine] - a new,
  /// concentric Circle (same center Point) at `radius + distance`. See the
  /// backend's `Sketch.offset_circle`.
  Future<OffsetCircleResultDto> offsetCircle(String sketchId, String circleId, double distance, {bool linked = true}) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/circles/$circleId/offset'),
              headers: _headers,
              body: jsonEncode({'distance': distance, 'linked': linked}),
            ),
        (body) => OffsetCircleResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// Offset Entities' Arc-shaped sibling to [offsetCircle] - a new,
  /// concentric Arc at `radius + distance`, same sweep. See the backend's
  /// `Sketch.offset_arc`.
  Future<OffsetArcResultDto> offsetArc(String sketchId, String arcId, double distance, {bool linked = true}) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/arcs/$arcId/offset'),
              headers: _headers,
              body: jsonEncode({'distance': distance, 'linked': linked}),
            ),
        (body) => OffsetArcResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// Offset Entities v2 (on-device feedback: "offset should allow the
  /// selection of multiple entities... if the origin lines are connected,
  /// the offset lines should be connected effectively trimming or
  /// extending the new lines to their intersect") - [entityIds] may be any
  /// mix of Line/Arc ids (not Circle - see the backend's `Sketch.
  /// offset_chain` for why). See that method's own doc comment for the
  /// corner-join algorithm and its v1 limits.
  Future<OffsetChainResultDto> offsetChain(String sketchId, List<String> entityIds, double distance, {bool linked = true}) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/offset-chain'),
              headers: _headers,
              body: jsonEncode({'entity_ids': entityIds, 'distance': distance, 'linked': linked}),
            ),
        (body) => OffsetChainResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// W1 (linked offset): every linked offset group of the sketch (`GET .../offset-groups`).
  Future<List<OffsetGroupDto>> listOffsetGroups(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/offset-groups'), headers: _headers),
        (body) => [for (final g in body as List<dynamic>) OffsetGroupDto.fromJson(g as Map<String, dynamic>)],
      );

  /// W1: sets a linked offset's signed [distance] (`PATCH .../offset-groups/{id}`; not 0, and a sign change moves every member to the other side of
  /// its source). The backend moves the members, holds the sources and solves; the answer is the solve result, as for a constraint value PATCH.
  Future<SolveResultDto> updateOffsetGroupDistance(String sketchId, String groupId, double distance) => _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/offset-groups/$groupId'),
              headers: _headers,
              body: jsonEncode({'distance': distance}),
            ),
        (body) => SolveResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// W1: dissolves a linked offset (`DELETE .../offset-groups/{id}`): the link is dropped and the members stay exactly where they are, as plain
  /// geometry with no constraint added. Also what deleting the group's dimension does.
  Future<void> dissolveOffsetGroup(String sketchId, String groupId) => _send(
        () => _httpClient.delete(_uri('/sketch/sketches/$sketchId/offset-groups/$groupId'), headers: _headers),
        (_) {},
      );

  /// Returns the ids of any of [circleId]'s own defining Points (center,
  /// radius, cardinal) the backend auto-pruned because nothing else
  /// references them anymore - see [deleteLine]'s own doc comment for the
  /// full "why".
  Future<List<String>> deleteCircle(String sketchId, String circleId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/circles/$circleId'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['pruned_point_ids'] as List<dynamic>)
            .map((e) => e as String)
            .toList(),
      );

  /// Offset Entities' `deleteCircle`-sibling - see that method's own doc
  /// comment.
  Future<List<String>> deleteArc(String sketchId, String arcId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/arcs/$arcId'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['pruned_point_ids'] as List<dynamic>)
            .map((e) => e as String)
            .toList(),
      );

  Future<List<String>> deleteEllipse(String sketchId, String ellipseId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/ellipses/$ellipseId'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['pruned_point_ids'] as List<dynamic>)
            .map((e) => e as String)
            .toList(),
      );

  Future<List<String>> deleteEllipseArc(String sketchId, String ellipseArcId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/ellipse-arcs/$ellipseArcId'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['pruned_point_ids'] as List<dynamic>)
            .map((e) => e as String)
            .toList(),
      );

  Future<List<String>> deletePolygon(String sketchId, String polygonId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/polygons/$polygonId'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['pruned_point_ids'] as List<dynamic>)
            .map((e) => e as String)
            .toList(),
      );

  Future<List<String>> deleteSlot(String sketchId, String slotId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/slots/$slotId'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['pruned_point_ids'] as List<dynamic>)
            .map((e) => e as String)
            .toList(),
      );

  Future<List<String>> deleteRectangle(String sketchId, String rectangleId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/rectangles/$rectangleId'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['pruned_point_ids'] as List<dynamic>)
            .map((e) => e as String)
            .toList(),
      );

  /// On-device feedback ("cascadeing deletion needs more finesse. if an
  /// entity from a rectangle, slot, polygon is deleted it should collapse
  /// into lines and constraints"): discards only the Polygon/Slot/
  /// Rectangle bookkeeping record itself - its own Lines/Arcs/Points/
  /// Constraints all keep existing as ordinary standalone geometry.
  /// Unlike [deletePolygon]/[deleteSlot]/[deleteRectangle] (which cascade-
  /// delete everything the wrapper owns), this is the right call once one
  /// of the shape's own pieces has already been deleted directly and the
  /// wrapper record is now meaningless bookkeeping.
  Future<void> collapsePolygon(String sketchId, String polygonId) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/polygons/$polygonId/collapse'),
              headers: _headers,
            ),
        (_) {},
      );

  Future<void> collapseSlot(String sketchId, String slotId) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/slots/$slotId/collapse'),
              headers: _headers,
            ),
        (_) {},
      );

  Future<void> collapseRectangle(String sketchId, String rectangleId) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/rectangles/$rectangleId/collapse'),
              headers: _headers,
            ),
        (_) {},
      );

  Future<List<String>> deleteSpline(String sketchId, String splineId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/splines/$splineId'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['pruned_point_ids'] as List<dynamic>)
            .map((e) => e as String)
            .toList(),
      );

  Future<List<String>> deleteText(String sketchId, String textId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/texts/$textId'),
              headers: _headers,
            ),
        (body) => ((body as Map<String, dynamic>)['pruned_point_ids'] as List<dynamic>)
            .map((e) => e as String)
            .toList(),
      );

  /// Direct-manipulation drag support: repositions a Point without
  /// re-solving (mirrors backend PointUpdate, which has no auto-solve) - the
  /// caller is expected to call [solve] itself once the drag ends.
  Future<PointDto> updatePoint(String sketchId, String pointId, double x, double y) => _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/points/$pointId'),
              headers: _headers,
              body: jsonEncode({'x': x, 'y': y}),
            ),
        (body) => PointDto.fromJson(body as Map<String, dynamic>),
      );

  Future<void> deleteConstraint(String sketchId, String constraintId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/constraints/$constraintId'),
              headers: _headers,
            ),
        (_) {},
      );

  /// Saves where the user put a dimension's label (`PUT .../constraints/{id}/label`). The backend does not re-solve for it.
  Future<void> putConstraintLabel(String sketchId, String constraintId, DimensionLabelPlacement placement) => _send(
        () => _httpClient.put(
              _uri('/sketch/sketches/$sketchId/constraints/$constraintId/label'),
              headers: _headers,
              body: jsonEncode(placement.toJson()),
            ),
        (_) {},
      );

  /// Saves how a dimension is read (`PUT .../constraints/{id}/label` with only `show`): "radius" / "diameter" for a circle or arc size, "semi" / "full" for
  /// an ellipse axis. The stored value never changes with it, and the placement the label has is left alone (F4, decision 10). Noted here at once, so
  /// [showOf] answers without a reload.
  Future<void> putConstraintShow(String sketchId, String constraintId, String show) => _send(
        () => _httpClient.put(
              _uri('/sketch/sketches/$sketchId/constraints/$constraintId/label'),
              headers: _headers,
              body: jsonEncode({'show': show}),
            ),
        (_) => _shows[constraintId] = show,
      );

  /// Puts a dimension's label back in its default place (`DELETE .../constraints/{id}/label`).
  Future<void> deleteConstraintLabel(String sketchId, String constraintId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/constraints/$constraintId/label'),
              headers: _headers,
            ),
        (_) {},
      );

  /// The angle-dimension ghost's confirm path - between two non-parallel
  /// Lines, mirrors [createVerticalConstraint]'s shape. [quadrant] (0-3) says which of the four angles at the vertex the value is; null
  /// leaves the backend's "nearest the current shape" rule.
  Future<ConstraintDto> createAngleConstraint(
    String sketchId,
    String line1Id,
    String line2Id,
    double angleDegrees, {int? number, 
    int? quadrant,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'type': 'angle',
                'line1_id': line1Id,
                'line2_id': line2Id,
                'angle_degrees': angleDegrees,
                if (quadrant != null) 'quadrant': quadrant,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  Future<List<ConstraintDto>> listConstraints(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/constraints'), headers: _headers),
        (body) => (body as List)
            .map((e) => ConstraintDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  /// Stage 13's Dimension workflow: creates a standalone `DistanceConstraint`
  /// between two existing Points - used for a line-length ghost (the line's
  /// own endpoints) and a V/H distance ghost (two tapped Points) alike, since
  /// the backend has no separate "line length" constraint type (see
  /// Sketch.add_distance_constraint).
  ///
  /// [orientation] (Prompt B item B3) is "linear" (default - the plain
  /// Euclidean distance), "horizontal", or "vertical" - the latter two pin
  /// only the X or Y separation, leaving the other axis free, so a
  /// horizontal/vertical dimension keeps its axis-locked nature after a
  /// solve instead of degrading into a plain linear distance.
  /// [provisional] marks a size-defining constraint a shape tool is
  /// auto-creating purely to pin geometry rigid at placement time, before
  /// the user has chosen a real size - see backend
  /// `DistanceConstraint.provisional`'s own doc comment. Leave it false
  /// (default) for any dimension the user actually asked for.
  Future<ConstraintDto> createDistanceConstraint(
    String sketchId,
    String pointAId,
    String pointBId,
    double distance, {int? number, 
    String orientation = 'linear',
    bool provisional = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'point_a_id': pointAId,
                'point_b_id': pointBId,
                'distance': distance,
                'orientation': orientation,
                'provisional': provisional,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  Future<ConstraintDto> createVerticalConstraint(String sketchId, String lineId, {int? number}) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 'type': 'vertical', 'line_id': lineId}),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  Future<ConstraintDto> createHorizontalConstraint(String sketchId, String lineId, {int? number}) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 'type': 'horizontal', 'line_id': lineId}),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Stage 15's value-less constraint buttons: each takes exactly two
  /// existing entity ids and has no numeric value to preview/confirm, unlike
  /// [createDistanceConstraint]/[createAngleConstraint] - mirrors
  /// [createVerticalConstraint]'s shape.
  Future<ConstraintDto> createCoincidentConstraint(
    String sketchId,
    String pointAId,
    String pointBId, {int? number,}
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'type': 'coincident',
                'point_a_id': pointAId,
                'point_b_id': pointBId,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Ties two Circles'/Arcs' centres together - see [ConcentricConstraintDto]'s
  /// doc comment.
  Future<ConstraintDto> createConcentricConstraint(
    String sketchId,
    String entity1Id,
    String entity2Id,
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({
                'type': 'concentric',
                'entity1_id': entity1Id,
                'entity2_id': entity2Id,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  Future<ConstraintDto> createParallelConstraint(
    String sketchId,
    String line1Id,
    String line2Id, {int? number,}
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'type': 'parallel',
                'line1_id': line1Id,
                'line2_id': line2Id,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  Future<ConstraintDto> createPerpendicularConstraint(
    String sketchId,
    String line1Id,
    String line2Id, {int? number,}
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'type': 'perpendicular',
                'line1_id': line1Id,
                'line2_id': line2Id,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  Future<ConstraintDto> createEqualLengthConstraint(
    String sketchId,
    String line1Id,
    String line2Id, {int? number,}
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'type': 'equal_length',
                'line1_id': line1Id,
                'line2_id': line2Id,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  Future<ConstraintDto> createCollinearConstraint(
    String sketchId,
    String line1Id,
    String line2Id, {int? number,}
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'type': 'collinear',
                'line1_id': line1Id,
                'line2_id': line2Id,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Stage 16 item 9's fix: a line-to-line distance dimension's confirm
  /// path now goes here instead of [createDistanceConstraint] - see
  /// LineDistanceConstraintDto's doc comment.
  Future<ConstraintDto> createLineDistanceConstraint(
    String sketchId,
    String line1Id,
    String line2Id,
    double distance, {int? number,}
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'type': 'line_distance',
                'line1_id': line1Id,
                'line2_id': line2Id,
                'distance': distance,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Stage 21 item 3's midpoint fix: pins a Point onto a Line (perpendicular
  /// distance, typically 0) - see PointLineDistanceConstraintDto's doc comment.
  Future<ConstraintDto> createPointLineDistanceConstraint(
    String sketchId,
    String pointId,
    String lineId,
    double distance, {int? number,}
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'type': 'point_line_distance',
                'point_id': pointId,
                'line_id': lineId,
                'distance': distance,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Stage 22 item 1's fix: pins a Point to a Line's geometric midpoint via
  /// the native SLVS_C_AT_MIDPOINT primitive - see AtMidpointConstraintDto's
  /// doc comment.
  Future<ConstraintDto> createAtMidpointConstraint(
    String sketchId,
    String pointId,
    String lineId, {int? number,}
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({if (number != null) 'number': number, 
                'type': 'at_midpoint',
                'point_id': pointId,
                'line_id': lineId,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Slot tool's own tangency wiring - see TangentConstraintDto's doc comment.
  Future<ConstraintDto> createTangentConstraint(
    String sketchId,
    String circleOrArcId,
    String lineId,
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({
                'type': 'tangent',
                'circle_or_arc_id': circleOrArcId,
                'line_id': lineId,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Two Arcs meeting smoothly at a shared endpoint Point - see
  /// CurveTangentConstraintDto's own doc comment. [sharedPointId] must be
  /// the same Point id used as one of each Arc's own start/end Points.
  Future<ConstraintDto> createCurveTangentConstraint(
    String sketchId,
    String entity1Id,
    String entity2Id,
    String sharedPointId,
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({
                'type': 'curve_tangent',
                'entity1_id': entity1Id,
                'entity2_id': entity2Id,
                'shared_point_id': sharedPointId,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Slot tool's own equal-radius wiring - see EqualRadiusConstraintDto's doc
  /// comment. [radius2PointId] optionally picks which of entity2's two rim
  /// Points (for an Arc) this tie is for - a Slot's second end-cap Arc needs
  /// this called twice, once per rim Point, since it has no single radius
  /// Point of its own once both its native radius constraints are removed.
  Future<ConstraintDto> createEqualRadiusConstraint(
    String sketchId,
    String entity1Id,
    String entity2Id, {
    String? radius2PointId,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({
                'type': 'equal_radius',
                'entity1_id': entity1Id,
                'entity2_id': entity2Id,
                if (radius2PointId != null) 'radius2_point_id': radius2PointId,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// The raw-Point counterpart to [createEqualRadiusConstraint], for a
  /// caller with no Circle/Arc entity id to tie to - e.g. the Polygon
  /// tool's own center/vertex pairs (see the backend's
  /// Sketch.add_equal_radius_constraint_from_points doc comment).
  Future<ConstraintDto> createEqualRadiusConstraintFromPoints(
    String sketchId,
    String center1PointId,
    String radius1PointId,
    String center2PointId,
    String radius2PointId,
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({
                'type': 'equal_radius_points',
                'center1_point_id': center1PointId,
                'radius1_point_id': radius1PointId,
                'center2_point_id': center2PointId,
                'radius2_point_id': radius2PointId,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// The "Line" half of "point coincident to line/curve" - see
  /// [PointOnLineConstraintDto]/backend `Sketch.add_point_on_line_constraint`.
  Future<ConstraintDto> createPointOnLineConstraint(
    String sketchId,
    String pointId,
    String lineId, {
    int? number,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({
                if (number != null) 'number': number,
                'type': 'point_on_line',
                'point_id': pointId,
                'line_id': lineId,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// The curved-entity half of "point coincident to line/curve" (Circle/Arc
  /// only) - see [PointOnCircleConstraintDto]/backend `Sketch.add_point_on_
  /// circle_constraint`.
  Future<ConstraintDto> createPointOnCircleConstraint(
    String sketchId,
    String pointId,
    String circleOrArcId, {
    int? number,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({
                if (number != null) 'number': number,
                'type': 'point_on_circle',
                'point_id': pointId,
                'circle_or_arc_id': circleOrArcId,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// The ellipse half of "point coincident to line/curve" - see
  /// [PointOnEllipseConstraintDto]/backend `Sketch.add_point_on_ellipse_
  /// constraint`.
  Future<ConstraintDto> createPointOnEllipseConstraint(
    String sketchId,
    String pointId,
    String ellipseId, {
    int? number,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({
                if (number != null) 'number': number,
                'type': 'point_on_ellipse',
                'point_id': pointId,
                'ellipse_id': ellipseId,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// The sketcher's "Fix" constraint - [entityId] may be a Point directly,
  /// or any multi-Point entity (Line/Circle/Arc/...), resolved server-side
  /// to every Point that defines it - see [FixedConstraintDto]/backend
  /// `Sketch.add_fixed_constraint`. "Unfix" is just [deleteConstraint] on
  /// the returned constraint's own id, same as any other constraint type.
  ///
  /// [number]: an undo re-making a Fix the user deleted sends the number it had (the backend gives it back unless it is taken, and does not
  /// check a numbered create for redundancy, part 4a).
  Future<ConstraintDto> createFixedConstraint(
    String sketchId,
    String entityId, {
    int? number,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({
                if (number != null) 'number': number,
                'type': 'fixed',
                'entity_id': entityId,
              }),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Bug report 2026-11-18 part D: pins an Arc's length (see [ArcLengthConstraintDto]). The backend refuses (400) a value that is not
  /// more than 0 and less than a full turn at the Arc's current radius.
  Future<ConstraintDto> createArcLengthConstraint(String sketchId, String arcId, double length) => _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/constraints'),
              headers: _headers,
              body: jsonEncode({'type': 'arc_length', 'arc_id': arcId, 'length': length}),
            ),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Bug report 2026-11-18 part D: makes any of the new dimension types from its `POST .../constraints` body (see
  /// `dimension_types.dart`'s `dimensionCreateJson`).
  Future<ConstraintDto> createDimension(String sketchId, Map<String, Object?> body) => _send(
        () => _httpClient.post(_uri('/sketch/sketches/$sketchId/constraints'), headers: _headers, body: jsonEncode(body)),
        (body) => ConstraintDto.fromJson(body as Map<String, dynamic>),
      );

  /// Stage 13's dimension-edit PATCH: updates an existing `DistanceConstraint`
  /// or `AngleConstraint`'s numeric value and re-solves server-side - see
  /// app/sketch/router.py's `update_constraint_value`. The backend rejects
  /// Vertical/Horizontal targets with a 422, surfaced as an [ApiException].
  /// [quadrant] (an angle only) also sets which of the four angles at the vertex the value is; null keeps the saved one.
  Future<SolveResultDto> updateConstraintValue(String sketchId, String constraintId, double value, {int? quadrant}) =>
      _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/constraints/$constraintId'),
              headers: _headers,
              body: jsonEncode({'value': value, if (quadrant != null) 'quadrant': quadrant}),
            ),
        (body) => SolveResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// [anchorPointIds] pins those Points for this one solve only (drag-solve
  /// semantics - see the backend's `SolveRequest` doc comment): the Point(s)
  /// the user just dragged stay exactly where dropped while the rest of the
  /// Sketch settles around them. [pointUpdates] is the drop's *wish*: positions the backend
  /// writes (atomically) before it solves, so syncing every point a drag moved is part of this
  /// one request instead of one PATCH per point. Omitting both (the common case, every call
  /// site that isn't a drag-drop) sends no body at all, same request the backend already
  /// handled before these parameters existed.
  ///
  /// [freedom] false asks the backend to skip the freedom analysis (the answer then has no `free_point_ids`): the throttled
  /// mid-drag solve, which keeps the last colours. Every other caller leaves it true.
  Future<SolveResultDto> solve(
    String sketchId, {
    List<String> anchorPointIds = const [],
    Map<String, (double, double)> pointUpdates = const {},
    bool freedom = true,
  }) =>
      _send(
        () => _httpClient.post(
          _uri('/sketch/sketches/$sketchId/solve'),
          headers: _headers,
          body: _solveBody(anchorPointIds, pointUpdates, freedom: freedom),
        ),
        (body) => SolveResultDto.fromJson(body as Map<String, dynamic>),
      );

  /// Phase 0 round-trip reduction: same solve semantics as [solve]
  /// (including [anchorPointIds]'s drag-solve pinning and [pointUpdates]'s wish), but returns the
  /// post-solve Points/Constraints/profile in the same response instead of
  /// requiring separate [listPoints]/[listConstraints]/[getProfile] calls
  /// afterward - the common "just finished a mutation" case.
  Future<SketchStateDto> solveAndRefresh(
    String sketchId, {
    List<String> anchorPointIds = const [],
    Map<String, (double, double)> pointUpdates = const {},
  }) =>
      _send(
        () => _httpClient.post(
          _uri('/sketch/sketches/$sketchId/solve-and-refresh'),
          headers: _headers,
          body: _solveBody(anchorPointIds, pointUpdates),
        ),
        (body) => SketchStateDto.fromJson(body as Map<String, dynamic>),
      );

  /// DIDSA-VR plan, phase 3: the reference (driven) dimensions of a sketch, with their current values.
  Future<List<ReferenceDimensionDto>> listReferenceDimensions(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/reference-dimensions'), headers: _headers),
        (body) => (body as List).map((e) => ReferenceDimensionDto.fromJson(e as Map<String, dynamic>)).toList(),
      );

  /// Adds a reference dimension ([kind] of the [refs], each `(type, id)`); the backend returns an identical existing one instead of a second, and a 400 with a
  /// reason when the entities do not make that kind of dimension.
  Future<ReferenceDimensionDto> createReferenceDimension(String sketchId, String kind, List<(String, String)> refs) => _send(
        () => _httpClient.post(
          _uri('/sketch/sketches/$sketchId/reference-dimensions'),
          headers: _headers,
          body: jsonEncode({
            'kind': kind,
            'refs': [for (final r in refs) {'type': r.$1, 'id': r.$2}],
          }),
        ),
        (body) => ReferenceDimensionDto.fromJson(body as Map<String, dynamic>),
      );

  Future<void> deleteReferenceDimension(String sketchId, String dimensionId) => _send(
        () => _httpClient.delete(_uri('/sketch/sketches/$sketchId/reference-dimensions/$dimensionId'), headers: _headers),
        (_) {},
      );

  String? _solveBody(List<String> anchorPointIds, Map<String, (double, double)> pointUpdates, {bool freedom = true}) {
    if (anchorPointIds.isEmpty && pointUpdates.isEmpty && freedom) return null;
    return jsonEncode({
      'anchor_point_ids': anchorPointIds,
      if (!freedom) 'freedom': false,
      if (pointUpdates.isNotEmpty)
        'point_updates': [
          for (final entry in pointUpdates.entries) {'id': entry.key, 'x': entry.value.$1, 'y': entry.value.$2},
        ],
    });
  }

  Future<ProfileDetectionDto> getProfile(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/profile'), headers: _headers),
        (body) => ProfileDetectionDto.fromJson(body as Map<String, dynamic>),
      );

  // --- Sketcher-roadmap Phase 7: 2D Pattern/Mirror --------------------------

  Future<List<SketchPatternInstanceDto>> listPatternInstances(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/pattern-instances'), headers: _headers),
        (body) => (body as List<dynamic>)
            .map((e) => SketchPatternInstanceDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<SketchPatternInstanceDto> createPatternInstance(
    String sketchId,
    List<String> sourceEntityIds,
    SketchPatternDirectionDto direction1,
    int count1,
    double spacing1, {
    bool reverse1 = false,
    SketchPatternDirectionDto? direction2,
    int count2 = 1,
    double spacing2 = 0.0,
    bool reverse2 = false,
  }) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/pattern-instances'),
              headers: _headers,
              body: jsonEncode({
                'source_entity_ids': sourceEntityIds,
                'direction_1': direction1.toJson(),
                'count_1': count1,
                'spacing_1': spacing1,
                'reverse_1': reverse1,
                if (direction2 != null) 'direction_2': direction2.toJson(),
                'count_2': count2,
                'spacing_2': spacing2,
                'reverse_2': reverse2,
              }),
            ),
        (body) => SketchPatternInstanceDto.fromJson(body as Map<String, dynamic>),
      );

  Future<SketchPatternInstanceDto> updatePatternInstance(
    String sketchId,
    String instanceId, {
    List<String>? sourceEntityIds,
    SketchPatternDirectionDto? direction1,
    int? count1,
    double? spacing1,
    bool? reverse1,
    SketchPatternDirectionDto? direction2,
    bool clearDirection2 = false,
    int? count2,
    double? spacing2,
    bool? reverse2,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/pattern-instances/$instanceId'),
              headers: _headers,
              body: jsonEncode({
                if (sourceEntityIds != null) 'source_entity_ids': sourceEntityIds,
                if (direction1 != null) 'direction_1': direction1.toJson(),
                if (count1 != null) 'count_1': count1,
                if (spacing1 != null) 'spacing_1': spacing1,
                if (reverse1 != null) 'reverse_1': reverse1,
                if (direction2 != null) 'direction_2': direction2.toJson(),
                if (clearDirection2) 'clear_direction_2': true,
                if (count2 != null) 'count_2': count2,
                if (spacing2 != null) 'spacing_2': spacing2,
                if (reverse2 != null) 'reverse_2': reverse2,
              }),
            ),
        (body) => SketchPatternInstanceDto.fromJson(body as Map<String, dynamic>),
      );

  Future<void> deletePatternInstance(String sketchId, String instanceId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/pattern-instances/$instanceId'),
              headers: _headers,
            ),
        (_) {},
      );

  Future<List<SketchMirrorInstanceDto>> listMirrorInstances(String sketchId) => _send(
        () => _httpClient.get(_uri('/sketch/sketches/$sketchId/mirror-instances'), headers: _headers),
        (body) => (body as List<dynamic>)
            .map((e) => SketchMirrorInstanceDto.fromJson(e as Map<String, dynamic>))
            .toList(),
      );

  Future<SketchMirrorInstanceDto> createMirrorInstance(
    String sketchId,
    List<String> sourceEntityIds,
    String mirrorLineId,
  ) =>
      _send(
        () => _httpClient.post(
              _uri('/sketch/sketches/$sketchId/mirror-instances'),
              headers: _headers,
              body: jsonEncode({'source_entity_ids': sourceEntityIds, 'mirror_line_id': mirrorLineId}),
            ),
        (body) => SketchMirrorInstanceDto.fromJson(body as Map<String, dynamic>),
      );

  Future<SketchMirrorInstanceDto> updateMirrorInstance(
    String sketchId,
    String instanceId, {
    List<String>? sourceEntityIds,
    String? mirrorLineId,
  }) =>
      _send(
        () => _httpClient.patch(
              _uri('/sketch/sketches/$sketchId/mirror-instances/$instanceId'),
              headers: _headers,
              body: jsonEncode({
                if (sourceEntityIds != null) 'source_entity_ids': sourceEntityIds,
                if (mirrorLineId != null) 'mirror_line_id': mirrorLineId,
              }),
            ),
        (body) => SketchMirrorInstanceDto.fromJson(body as Map<String, dynamic>),
      );

  Future<void> deleteMirrorInstance(String sketchId, String instanceId) => _send(
        () => _httpClient.delete(
              _uri('/sketch/sketches/$sketchId/mirror-instances/$instanceId'),
              headers: _headers,
            ),
        (_) {},
      );

  void close() => _httpClient.close();
}
