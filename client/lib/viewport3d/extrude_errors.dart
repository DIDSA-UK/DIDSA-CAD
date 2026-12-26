import '../api/sketch_api_client.dart';

/// What the user is told when an Extrude, a Sweep or a Revolve is refused, for the refusals that carry a type and no sentence
/// (`docs/extrude-worker-briefs.md`, "Errors"). Null for any other error: its own message stands.
String? extrudeRefusalMessage(ApiException error) {
  final detail = error.detail;
  final reason = detail?['reason'];
  switch (error.detailType) {
    case 'thin_extrude_failed' || 'thin_sweep_failed':
      return switch (reason) {
        'too_thick' => 'The wall is too thick for this sketch. Try a smaller thickness or the other side.',
        'overlaps' => 'The wall runs into itself. Try a smaller thickness or the other side.',
        _ => 'A wall of this thickness could not be made from this sketch. Try another thickness or the other side.',
      };
    case 'direction_in_sketch_plane':
      return 'This direction lies in the sketch plane. Pick one that leaves it.';
    case 'draft_not_supported':
      return switch (detail?['with']) {
        'direction' => 'Draft does not work with a direction. Turn Draft off or go back to Normal to sketch plane.',
        'through_all' => 'Draft does not work with Through all. Turn Draft off or type the distances.',
        'up_to_face' => 'Draft does not work with Up to face. Turn Draft off or type the distances.',
        _ => 'Draft works only with typed distances.',
      };
    case 'through_all_needs_cut':
      return 'Through all is for a cut only.';
    case 'invalid_end':
      return switch (reason) {
        'missing' => 'Pick the face or plane to stop at.',
        'not_wanted' => 'A face to stop at goes only with Up to face.',
        'both_sides' => 'Up to face goes one way only.',
        'depends_on_this_feature' => 'That face or plane is made from this Extrude. Pick another one.',
        _ => 'This Extrude cannot end there.',
      };
    case 'invalid_direction_ref' when reason == 'depends_on_this_feature':
      return 'That direction is made from this Extrude. Choose another one.';
    case 'invalid_axis_ref' when reason == 'axis_not_in_sketch_plane':
      return 'The axis must lie in the plane of the sketch. Pick another one.';
    case 'non_linear_edge':
      return 'That edge is curved. Pick a straight edge or a line.';
    case 'reference_not_upstream':
      return detail?['field'] == 'direction_ref'
          ? 'That direction comes after this Extrude in the tree. Choose one that is there before it.'
          : 'That face or plane comes after this Extrude in the tree. Pick one that is there before it.';
    case 'up_to_face_misses':
      return 'That face does not cover the whole profile on this side. Pick another face, or tap Flip direction.';
    default:
      return null;
  }
}

/// Runs [request], and says a refusal in [extrudeRefusalMessage]'s words.
Future<T> withPlainExtrudeRefusals<T>(Future<T> Function() request) async {
  try {
    return await request();
  } on ApiException catch (e) {
    final message = extrudeRefusalMessage(e);
    if (message == null) rethrow;
    throw ApiException(message, statusCode: e.statusCode, detail: e.detail);
  }
}
