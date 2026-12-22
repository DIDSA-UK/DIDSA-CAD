import 'package:vector_math/vector_math.dart' as vm;

import '../api/document_api_client.dart';
import '../assembly/occurrence_visibility.dart' show pathEquals;

/// The look of a selected thing that is hidden (a part, body, surface, curve, sketch, plane or Origin item): the selection's own colour,
/// see-through. It is drawn both when Hide is used on something that stays selected and when a hidden thing is selected in the tree, so
/// it can be found without being shown. The solid selected look stays for what is really there. Drawn only: a ghost is never hovered,
/// picked or measured.

/// How solid a ghost's faces are. A closed body shows a front and a back layer, so it reads as roughly twice this.
const double kHiddenSelectionFaceOpacity = 0.2;

/// How solid a ghost's lines and points are (edges, curves, sketches, a plane's border, an Origin axis): more than its faces, since they
/// are thin.
const double kHiddenSelectionLineOpacity = 0.5;

/// [selected] (the solid selected colour) at a ghost's [opacity].
vm.Vector4 hiddenSelectionColor(vm.Vector4 selected, double opacity) => vm.Vector4(selected.x, selected.y, selected.z, opacity);

/// The joined paths of the placed [instances] that are hidden, less the focused one ([focusedPath]): its bodies are the live ones, drawn
/// (or hidden) on their own.
Set<String> hiddenInstanceKeys(List<AssemblyOccurrenceInstanceDto> instances, {List<String> focusedPath = const []}) => {
      for (final i in instances)
        if (i.hidden && !(focusedPath.isNotEmpty && pathEquals(i.occurrencePath, focusedPath))) i.occurrencePath.join('/'),
    };

/// [segments] (a part's own geometry) placed by [transform], or as they are without one.
List<(vm.Vector3, vm.Vector3)> placeSegments(List<(vm.Vector3, vm.Vector3)> segments, vm.Matrix4? transform) =>
    transform == null ? segments : [for (final (a, b) in segments) (transform.transformed3(a), transform.transformed3(b))];
