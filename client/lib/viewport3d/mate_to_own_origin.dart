import '../api/document_api_client.dart';
import '../assembly/occurrence_visibility.dart' show topLevelOccurrenceId;
import 'component_context_menu.dart' show kGroundedMateToOriginReason;

/// Origin O7 (`docs/origin-scope.md` section 14): a mate of a grounded component to the open part's own Origin (the assembly's, at the root).
/// Neither side can move: the component is grounded and the part's own content never moves, so the backend stores the mate and solves nothing.
/// The old message ("Float it first, or mate the other part to it") offered a second remedy, mating the other part to it, that does not exist for the
/// part's own Origin; "Float it first" does. So the New Mate tool refuses it before sending, in Mate to origin's words ([kGroundedMateToOriginReason]).
const String kGroundedMateToOwnOriginMessage = "Can't mate a grounded component to the Origin. $kGroundedMateToOriginReason.";

/// Whether [ref] is one of the open part's own Origin items: its occurrence id is `""` (the part's own content) and it names `point_ref {fixed_point}`,
/// `axis_ref {fixed_axis}` or `plane_ref {fixed_plane}`.
bool isOwnOriginReference(MateEntityRefDto ref) =>
    ref.occurrenceId.isEmpty &&
    (ref.pointRef?.fixedPoint != null || ref.axisRef?.fixedAxis != null || ref.planeRef?.fixedPlane != null);

/// The refusal for a mate whose [references] pair an own Origin item with a component whose top-level occurrence [isGrounded] says is grounded, or
/// null. [isGrounded] is asked with a top-level occurrence id (a reference into a sub-assembly `outer/inner` is driven by moving `outer`). A
/// Width side (a mid-plane) is not an Origin item, and a mate whose other side is floating is not refused: the solver moves that side.
String? groundedMateToOwnOriginRefusal(List<MateEntityRefDto> references, bool Function(String topLevelOccurrenceId) isGrounded) {
  if (!references.any(isOwnOriginReference)) return null;
  for (final ref in references) {
    if (ref.occurrenceId.isEmpty) continue;
    if (isGrounded(topLevelOccurrenceId(ref.occurrenceId))) return kGroundedMateToOwnOriginMessage;
  }
  return null;
}
