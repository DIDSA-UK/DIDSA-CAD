import 'dart:async';

import '../api/document_api_client.dart';
import '../api/sketch_api_client.dart';
import 'selection_hit_test.dart';
import 'tool_notice.dart' show warningSentences;
import 'wrap_panel.dart';

/// The state of one run of the Wrap tool and the requests it sends. `PartScreen` owns one for its whole life: it decides when the tool
/// opens and closes, refreshes the mesh and draws what [showPreview] works out.
class WrapTool {
  /// The "pick a sketch" step, and the sketches it can be picked from.
  bool pickingSketch = false;
  Set<String> pickableSketchIds = {};

  /// A curved face chosen before the sketch was (the face's own "Wrap" action), until the panel opens.
  SubShapeRefDto? pendingFaceRef;

  /// Non-null while the panel is open.
  FeatureDto? sketchFeature;
  bool get active => sketchFeature != null;

  List<SketchEntityRefDto> profileRefs = const [];
  SubShapeRefDto? faceRef;
  WrapValues values = const WrapValues();

  /// The Feature in the Part that is being previewed: made by this run, or the one being edited.
  String? previewId;
  bool editing = false;

  /// The edited Feature as it was, for Cancel; [changed] once the server has taken something else.
  FeatureDto? _before;
  bool changed = false;

  /// The server's message for what it last refused.
  String? error;

  /// Set once Done or Cancel is under way: nothing more is sent.
  bool closing = false;

  Set<SelectionEntityRef>? entitiesBefore;

  /// The preview: the face's body as the Wrap leaves it, drawn in place of the pickable one, and the bodies it adds.
  String? overlayBodyId;
  MeshDto? overlayMesh;
  List<BodyMeshDto> extraBodies = const [];

  Timer? _debounce;
  Future<void> _queue = Future.value();

  void open(FeatureDto sketch, {List<SketchEntityRefDto> profiles = const []}) {
    final face = pendingFaceRef;
    close();
    sketchFeature = sketch;
    profileRefs = profiles;
    faceRef = face;
  }

  /// Opens on an existing Wrap. False when it cannot be edited (its sketch is gone).
  bool openForEdit(FeatureDto feature, FeatureDto? sketch) {
    final face = feature.wrapFaceRef;
    final output = feature.wrapOutput;
    if (sketch == null || face == null || output == null) return false;
    close();
    sketchFeature = sketch;
    profileRefs = feature.profileRefs;
    // A lost face is not offered back: its index names whatever face has that number now.
    faceRef = feature.lostReferences.contains('face_ref') ? null : face;
    values = WrapValues(
      output: WrapOutput.fromApiValue(output),
      height: feature.wrapHeight ?? 1,
      otherSide: feature.wrapOtherSide,
      turnDegrees: feature.wrapTurnDegrees,
      mirrored: feature.wrapMirrored,
    );
    previewId = feature.id;
    editing = true;
    _before = feature;
    error = feature.warnings.isEmpty ? null : warningSentences(feature.warnings).first;
    return true;
  }

  /// Ends the run: everything but [pickingSketch] goes.
  void close() {
    _debounce?.cancel();
    pendingFaceRef = null;
    sketchFeature = null;
    profileRefs = const [];
    faceRef = null;
    values = const WrapValues();
    previewId = null;
    editing = false;
    _before = null;
    changed = false;
    error = null;
    closing = false;
    clearPreview();
  }

  void clearPreview() {
    overlayBodyId = null;
    overlayMesh = null;
    extraBodies = const [];
  }

  /// Runs [apply] once typing has paused.
  void schedule(void Function() apply) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 500), apply);
  }

  void cancelScheduled() => _debounce?.cancel();

  /// Runs [job] after whatever was asked for before it, so that a first preview is made once and Cancel sees what there is to undo.
  Future<T> queued<T>(Future<T> Function() job) {
    final result = _queue.then((_) => job());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Makes the Feature, or brings it up to date, with what the panel and the face say now. True when the server took it; false when there
  /// is nothing to send or it refused, in which case [error] says why and nothing typed is touched. [onCreated] gets a new Feature's id.
  Future<bool> send(DocumentApiClient api, String partId, {required void Function(String id) onCreated}) async {
    final sketch = sketchFeature;
    final face = faceRef;
    final now = values;
    if (sketch == null || face == null || !now.isValid) return false;
    try {
      final id = previewId;
      if (id == null) {
        final created = await api.createWrapFeature(
          partId,
          sketchFeatureId: sketch.id,
          profileRefs: profileRefs,
          faceRef: face,
          output: now.output.apiValue,
          height: now.height ?? 1,
          otherSide: now.otherSide,
          turnDegrees: now.turnDegrees!,
          mirrored: now.mirrored,
        );
        previewId = created.id;
        onCreated(created.id);
      } else {
        await api.updateWrapFeature(
          partId,
          id,
          faceRef: face,
          output: now.output.apiValue,
          height: now.height,
          otherSide: now.otherSide,
          turnDegrees: now.turnDegrees,
          mirrored: now.mirrored,
        );
        changed = true;
      }
    } on ApiException catch (e) {
      final message = e.detail?['message'];
      error = message is String ? message : e.message;
      return false;
    }
    error = null;
    return true;
  }

  /// Said when [restore] cannot put an edited Wrap back.
  static const String notRestoredMessage = 'The Wrap could not be put back as it was, so it keeps the changes.';

  /// Puts an edited Feature back as it was; nothing to do when the server never took a change. False when it cannot be done: the server
  /// builds what it is given, so it refuses a Wrap that was broken before, and a lost face's old number would now name another face.
  Future<bool> restore(DocumentApiClient api, String partId) async {
    final before = _before;
    if (before == null || !changed) return true;
    if (before.lostReferences.contains('face_ref')) return false;
    try {
      await api.updateWrapFeature(
        partId,
        before.id,
        faceRef: before.wrapFaceRef,
        output: before.wrapOutput,
        height: before.wrapHeight,
        profileRefs: before.profileRefs,
        otherSide: before.wrapOtherSide,
        turnDegrees: before.wrapTurnDegrees,
        mirrored: before.wrapMirrored,
      );
    } on ApiException catch (e) {
      if (e.statusCode != 422) rethrow;
      return false;
    }
    return true;
  }

  /// Takes [withWrap], the Part's mesh with the Wrap in it, against [stable], the pickable one without it.
  void showPreview(List<BodyMeshDto> withWrap, List<BodyMeshDto> stable) {
    final stableIds = {for (final body in stable) body.bodyId};
    final face = faceRef;
    final onBody = values.output == WrapOutput.raise || values.output == WrapOutput.engrave;
    overlayBodyId = onBody ? face?.bodyId : null;
    overlayMesh = null;
    if (overlayBodyId != null) {
      // No body of that id any more (it came apart): the old one is not drawn, its pieces are among [extraBodies].
      overlayMesh = MeshDto(vertices: const [], normals: const [], triangleIndices: const []);
      for (final body in withWrap) {
        if (body.bodyId == overlayBodyId) overlayMesh = body.mesh;
      }
    }
    extraBodies = [for (final body in withWrap) if (!stableIds.contains(body.bodyId) && body.source != 'placeholder') body];
  }

  void dispose() => _debounce?.cancel();
}
