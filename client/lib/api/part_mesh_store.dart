import 'document_api_client.dart' show BodyMeshDto, MeshDto;

/// The meshes of the last few answers to `getPartMesh`, by `mesh_key`: a body whose key is here need not be sent again, and gets the very same
/// [MeshDto], by which the viewport knows that there is nothing to rebuild.
///
/// Only for one part of one session on one server ([at]'s `place`): another one starts empty. A key means nothing after a restart of the server,
/// so an old one is simply not known there.
class PartMeshStore {
  /// More than one, because a tool being edited asks for the part without its feature, then with it again.
  static const int _answersKept = 4;

  /// The triangles and edge segments kept beside those of the newest answer (some 130 MB), the newest first: every change of one very big body
  /// would else leave another copy of it behind.
  static const int _olderKept = 150000;

  String? _place;

  /// The newest last.
  final List<Map<String, MeshDto>> _answers = [];

  /// What is held for [place], as it is now: a later answer does not take anything out of it.
  Map<String, MeshDto> at(String place) {
    if (place != _place) {
      clear();
      _place = place;
    }
    return {for (final answer in _answers) ...answer};
  }

  /// An answer for a part that is no longer the one asked about is not kept.
  void keep(String place, List<BodyMeshDto> bodies) {
    if (place != _place) return;
    final answer = {
      for (final body in bodies)
        if (body.meshKey case final key?) key: body.mesh,
    };
    if (answer.isEmpty) return;
    // Coarse stand-ins are only some of the bodies, drawn beside the last whole answer: that one stays the newest.
    final coarse = _answers.isNotEmpty && bodies.every((body) => body.source == 'coarse');
    _answers.insert(coarse ? _answers.length - 1 : _answers.length, answer);
    if (_answers.length > _answersKept) _answers.removeAt(0);

    final kept = {..._answers.last.keys};
    var room = _olderKept;
    for (final older in _answers.reversed.skip(1)) {
      older.removeWhere((key, mesh) {
        if (kept.contains(key)) return false;
        final size = mesh.triangleIndices.length + mesh.edges.length ~/ 6;
        if (size > room) return true;
        room -= size;
        kept.add(key);
        return false;
      });
    }
  }

  void clear() {
    _place = null;
    _answers.clear();
  }
}
