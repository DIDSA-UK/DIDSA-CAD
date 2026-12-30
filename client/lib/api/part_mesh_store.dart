import 'document_api_client.dart' show BodyMeshDto, MeshDto;

/// The meshes of the last few answers to `getPartMesh`, by `mesh_key`: a body whose key is here need not be sent again, and gets the very same
/// [MeshDto], by which the viewport knows that there is nothing to rebuild.
///
/// Only for one part of one session on one server ([at]'s `place`): another one starts empty. A key means nothing after a restart of the server,
/// so an old one is simply not known there.
class PartMeshStore {
  /// More than one, because a tool being edited asks for the part without its feature, then with it again.
  static const int _answersKept = 4;

  /// Of each body the newest mesh and the one before it are kept, however big; older ones only while they have no more triangles and edge
  /// segments than this together (some 100 MB). Else every change of one very big body would leave another copy of it behind.
  static const int _olderKept = 100000;

  String? _place;

  /// The newest last. By `mesh_key`.
  final List<Map<String, BodyMeshDto>> _answers = [];

  /// What is held for [place], as it is now: a later answer does not take anything out of it.
  Map<String, MeshDto> at(String place) {
    if (place != _place) {
      clear();
      _place = place;
    }
    return {
      for (final answer in _answers)
        for (final MapEntry(:key, :value) in answer.entries) key: value.mesh,
    };
  }

  /// An answer for a part that is no longer the one asked about is not kept.
  void keep(String place, List<BodyMeshDto> bodies) {
    if (place != _place) return;
    _answers.add({
      for (final body in bodies)
        if (body.meshKey case final key?) key: body,
    });
    if (_answers.length > _answersKept) _answers.removeAt(0);
    _dropOldVersions();
  }

  void _dropOldVersions() {
    // The coarse stand-in of a body is no older version of it: it has a `source` of its own.
    final versions = <(String, String), Set<String>>{};
    final dropped = <String>{};
    var older = 0;
    for (final answer in _answers.reversed) {
      for (final MapEntry(:key, value: body) in answer.entries) {
        final seen = versions.putIfAbsent((body.source, body.bodyId), () => {});
        if (!seen.add(key) || seen.length <= 2) continue;
        final size = body.mesh.triangleIndices.length + body.mesh.edges.length ~/ 6;
        if (older + size > _olderKept) {
          dropped.add(key);
        } else {
          older += size;
        }
      }
    }
    for (final answer in _answers) {
      answer.removeWhere((key, _) => dropped.contains(key));
    }
  }

  void clear() {
    _place = null;
    _answers.clear();
  }
}
