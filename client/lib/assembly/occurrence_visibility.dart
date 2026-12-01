import '../api/document_api_client.dart';

/// Assembly support Phase 4 (`docs/assembly-scope.md` §3): folds
/// [PartScreen]'s two purely client-side Hide/Isolate overlays into each
/// [OccurrenceDto]'s own [OccurrenceDto.hidden] field, without ever
/// mutating [occurrences] itself - the one place this combination happens,
/// so [AssemblyTreePanel] (which only ever reads [OccurrenceDto.hidden]
/// directly) and the 3D viewport (via `PartScreen._refreshAssemblyMesh`'s
/// own instance-hidden field) never need their own copy of this logic.
///
/// No backend mutation endpoint exists for Occurrences at all
/// (`docs/assembly-scope.md` §2e's own documented gap) - [hiddenOccurrenceIds]/
/// [isolatedOccurrenceId] are pure session state a real "Hide"/"Isolate"
/// action can only ever OR onto whatever the backend already reports, never
/// override it: an Occurrence whose own [OccurrenceDto.hidden] arrived from
/// the backend as `true` (e.g. loaded from a file saved with it hidden)
/// stays hidden regardless of what's in either set - there is nothing here
/// that could ever un-hide it, a real (and honestly documented, not
/// papered-over) limitation of shipping Hide/Show with no mutation endpoint
/// to persist against.
///
/// [isolatedOccurrenceId], when non-null, hides every *other* Occurrence -
/// at most one Occurrence stays isolated at a time, unlike
/// [hiddenOccurrenceIds] which has no such cap.
List<OccurrenceDto> applyOccurrenceVisibilityOverrides(
  List<OccurrenceDto> occurrences, {
  required Set<String> hiddenOccurrenceIds,
  required String? isolatedOccurrenceId,
}) {
  return [
    for (final occurrence in occurrences)
      OccurrenceDto(
        id: occurrence.id,
        externalRef: occurrence.externalRef,
        resolvedPartId: occurrence.resolvedPartId,
        nameOverride: occurrence.nameOverride,
        transform: occurrence.transform,
        suppressed: occurrence.suppressed,
        hidden: occurrence.hidden ||
            hiddenOccurrenceIds.contains(occurrence.id) ||
            (isolatedOccurrenceId != null && occurrence.id != isolatedOccurrenceId),
        // Bug fix (found alongside the `color` field below): `fixed` was
        // missing from this reconstruction too - every Occurrence's own
        // "Fix" state silently reset to `false` the instant Hide/Isolate
        // was used anywhere in this session, since this function rebuilds a
        // fresh `OccurrenceDto` per entry (to fold the visibility overrides
        // into `hidden`) and every field left off that constructor falls
        // back to its own default.
        fixed: occurrence.fixed,
        // Bug report (assembly testing): same gap as `fixed` just above -
        // without this, a colour-disc override would appear to "forget"
        // itself the same way.
        color: occurrence.color,
      ),
  ];
}

/// [applyOccurrenceVisibilityOverrides]'s sibling for Phase 2's own placed-
/// instance list ([AssemblyOccurrenceInstanceDto], `AssemblyMeshDto.instances`
/// - what actually feeds the 3D viewport, `PartViewport.assemblyInstances`)
/// rather than the Assembly tree's own [OccurrenceDto] list - needed
/// because the two are keyed differently: an [OccurrenceDto] is only ever
/// shown at *one* nesting level (whichever Part [AssemblyFocusStack.current]
/// currently is), so its own bare `id` is enough to match a
/// [hiddenOccurrenceIds]/[isolatedOccurrenceId] entry directly, but a
/// placed instance's [AssemblyOccurrenceInstanceDto.occurrencePath] is the
/// *whole chain* of Occurrence ids from the true root down to it - Hide/
/// Isolate toggled on an Occurrence at any level must hide every instance
/// nested underneath it too (the standard "hiding an assembly hides its
/// own contents" CAD convention), which checking only the path's *last*
/// segment would miss entirely.
///
/// [isolatedOccurrenceId] keeps visible every instance whose own path
/// contains it (the isolated Occurrence's own placed instance, and
/// anything nested inside it), same "isolating a subassembly still shows
/// its own contents" convention - not just an exact path match.
List<AssemblyOccurrenceInstanceDto> applyInstanceVisibilityOverrides(
  List<AssemblyOccurrenceInstanceDto> instances, {
  required Set<String> hiddenOccurrenceIds,
  required String? isolatedOccurrenceId,
}) {
  return [
    for (final instance in instances)
      AssemblyOccurrenceInstanceDto(
        occurrencePath: instance.occurrencePath,
        partId: instance.partId,
        worldTransform: instance.worldTransform,
        hidden: instance.hidden ||
            instance.occurrencePath.any(hiddenOccurrenceIds.contains) ||
            (isolatedOccurrenceId != null && !instance.occurrencePath.contains(isolatedOccurrenceId)),
        // Bug report (assembly testing): same "every field left off this
        // reconstruction falls back to its own default" gap
        // [applyOccurrenceVisibilityOverrides] has for `fixed`/`color`.
        color: instance.color,
        appearance: instance.appearance,
        faceAppearances: instance.faceAppearances,
      ),
  ];
}

/// A4 (`docs/assembly-tree-overhaul-scope.md` 9.6): [instances] with every instance at or below one of [hiddenPaths] hidden. [hiddenPaths] are
/// full occurrence paths from the document root, joined with `/` (`['a', 'b']` is `a/b`), so hiding a child under one placement of a
/// sub-assembly leaves the same child under the other placement alone: unlike [applyInstanceVisibilityOverrides], which matches a bare id
/// anywhere in a path and so would hide both. Hiding a row hides what is nested inside it. [instances] itself when [hiddenPaths] is empty.
List<AssemblyOccurrenceInstanceDto> applyHiddenPaths(List<AssemblyOccurrenceInstanceDto> instances, Set<String> hiddenPaths) {
  if (hiddenPaths.isEmpty) return instances;
  bool hiddenBy(List<String> path) {
    var key = '';
    for (final segment in path) {
      key = key.isEmpty ? segment : '$key/$segment';
      if (hiddenPaths.contains(key)) return true;
    }
    return false;
  }

  return [
    for (final instance in instances)
      if (instance.hidden || !hiddenBy(instance.occurrencePath))
        instance
      else
        AssemblyOccurrenceInstanceDto(
          occurrencePath: instance.occurrencePath,
          partId: instance.partId,
          worldTransform: instance.worldTransform,
          hidden: true,
          color: instance.color,
          appearance: instance.appearance,
          faceAppearances: instance.faceAppearances,
        ),
  ];
}

/// Phase 4 fix (`docs/assembly-scope.md` §5 appendix item 4, resolved):
/// true if [occurrencePath] identifies the currently-focused Occurrence's
/// own placed instance, or something nested inside it - a plain list-
/// prefix check against [focusedOccurrencePath]
/// (`AssemblyFocusStack.currentOccurrencePath`). This is the "and its
/// children" half of §2d's original deferred-to-Phase-4 language ("focus
/// part *and its children* opaque, peers and parents translucent") -
/// Phase 4 as first shipped only matched on `instance.partId ==
/// AssemblyFocusStack.current` (an exact target-Part match), which reads a
/// genuinely nested instance the same as a peer/parent; this function
/// replaces that exact-match check everywhere `PartViewport` decides
/// opacity/selectability (`_syncAssemblyInstanceNodes`/
/// `_hoverHitTestComponents`).
///
/// [focusedOccurrencePath] empty (nothing focused - `AssemblyFocusStack.
/// isFocused == false`) never matches anything; callers already gate on
/// that condition separately wherever they need the "nothing focused, so
/// treat everything as primary" fallback (mirrors
/// `mesh_geometry.dart`'s `assemblyInstanceOpacity`'s own `focusActive`
/// parameter being checked ahead of `isFocusedInstance`, not folded into
/// this function). [occurrencePath] shorter than [focusedOccurrencePath]
/// can never be a match (nothing is "nested inside" something deeper than
/// itself) - checked before the segment-by-segment comparison as a cheap
/// early exit, not because the loop below would get it wrong.
bool isOccurrencePathWithinFocus(List<String> occurrencePath, List<String> focusedOccurrencePath) {
  if (focusedOccurrencePath.isEmpty) return false;
  if (occurrencePath.length < focusedOccurrencePath.length) return false;
  for (var i = 0; i < focusedOccurrencePath.length; i++) {
    if (occurrencePath[i] != focusedOccurrencePath[i]) return false;
  }
  return true;
}

/// Edit Alone (`docs/view-override-edit-alone-sketch-origin-plan.md` Item 2): whether a placed instance is drawn while the
/// rest of the assembly is hidden. Only the target and what is nested inside it; the root's own `[]` instance, siblings and
/// ancestors are not. [focusedPath] empty means nothing is focused (Edit Alone is never on then), so nothing shows.
bool soloFocusShowsInstance(List<String> occurrencePath, List<String> focusedPath) =>
    isOccurrencePathWithinFocus(occurrencePath, focusedPath);

/// Assembly support Phase 12 (`docs/assembly-scope.md` §6 `[18]`):
/// [isOccurrencePathWithinFocus]'s stricter sibling - true only for
/// [occurrencePath] naming an *immediate* child of [focusedOccurrencePath]
/// (exactly one segment deeper), not any arbitrarily-nested descendant.
/// `PartScreen._gizmoTargetOccurrence` uses this to decide whether the
/// Move/Rotate gizmo should target a selected Occurrence while a focus is
/// active - the gizmo's own v1 scope (Phase 5's own docstring) is still
/// "only an Occurrence whose local and world transforms are directly
/// usable," true for a *direct* child of whichever Part is currently
/// focused (its `OccurrenceDto.transform` is relative to that focused
/// Part, the same relationship a top-level Occurrence has to the document
/// root when nothing is focused), but not yet for a grandchild or deeper
/// (still out of scope, unchanged by this phase).
///
/// [focusedOccurrencePath] empty means nothing is focused - every
/// `PartScreen._occurrences` entry is then a top-level Occurrence, which
/// this function correctly treats as a direct child of "the root," the
/// same "empty focus path is the document root's own frame" convention
/// [isOccurrencePathWithinFocus] itself does not need (it deliberately
/// returns `false` for an empty focus, since "within focus" is meaningless
/// when nothing is focused - this predicate's own meaning, "one level
/// below whatever frame is current," still holds at the root).
bool isDirectChildOfFocus(List<String> occurrencePath, List<String> focusedOccurrencePath) {
  return occurrencePath.length == focusedOccurrencePath.length + 1 &&
      pathEquals(occurrencePath.sublist(0, focusedOccurrencePath.length), focusedOccurrencePath);
}

/// Assembly support Phase 12: the exact-path lookup
/// `PartScreen._displayAssemblyInstances`'s nested live-drag overlay needs
/// - the focused sub-assembly's own current placed instance (to compose the
/// gizmo's live *local* transform through, via `mesh_geometry.dart`'s
/// `composeRigidTransforms`, into the *world* transform
/// [overrideInstanceTransform] requires) - `null` if [path] names no known
/// instance (e.g. the assembly mesh hasn't been (re)fetched yet for the
/// currently-focused Part).
AssemblyOccurrenceInstanceDto? findInstanceAtPath(List<AssemblyOccurrenceInstanceDto> instances, List<String> path) {
  for (final instance in instances) {
    if (pathEquals(instance.occurrencePath, path)) return instance;
  }
  return null;
}

/// Assembly support Phase 5: the Move/Rotate gizmo's own live-drag overlay
/// - the pure matching logic behind `PartScreen._displayAssemblyInstances`,
/// kept separate and directly testable the same way
/// [applyOccurrenceVisibilityOverrides]/[applyInstanceVisibilityOverrides]
/// already are. Replaces the world transform of whichever instance's own
/// `occurrencePath` exactly equals [targetOccurrencePath] with
/// [transform] - every other instance passes through unchanged. Without
/// this, dragging the gizmo would move the manipulator handles while the
/// actual placed geometry stayed frozen at its pre-drag position until the
/// backend PATCH/refetch completed.
///
/// An exact-path match, not a prefix/containment one (unlike
/// [isOccurrencePathWithinFocus]) - the gizmo only ever moves the one
/// instance it's actually attached to, never anything nested inside it (a
/// child Occurrence's own placement is relative to its parent, so it moves
/// along automatically once the world transform this function *does*
/// override is recomposed - overriding it a second time here would be
/// wrong, not merely redundant).
List<AssemblyOccurrenceInstanceDto> overrideInstanceTransform(
  List<AssemblyOccurrenceInstanceDto> instances, {
  required List<String> targetOccurrencePath,
  required RigidTransformDto transform,
}) {
  return [
    for (final instance in instances)
      if (pathEquals(instance.occurrencePath, targetOccurrencePath))
        AssemblyOccurrenceInstanceDto(
          occurrencePath: instance.occurrencePath,
          partId: instance.partId,
          worldTransform: transform,
          hidden: instance.hidden,
          // Bug report (assembly testing): same "every field left off this
          // reconstruction falls back to its own default" gap this file's
          // other two DTO-rebuilding functions have for `color` - without
          // this, a coloured component would flash back to the neutral
          // default tint for the duration of every Move/Rotate gizmo drag.
          color: instance.color,
          appearance: instance.appearance,
          faceAppearances: instance.faceAppearances,
        )
      else
        instance,
  ];
}

/// Assembly support Phase 20 (`docs/assembly-scope.md` §6 `[24]`): made
/// public (was a private helper of this file alone) so
/// `PartViewportState._syncAssemblyInstanceNodes` can use the same
/// exact-match logic to skip the placed instance now covered by
/// `_syncMeshNode`'s own focus-transform-aware render path, rather than
/// re-deriving an equivalent comparison.
bool pathEquals(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// F9(b): a pick's occurrence path (root-based: the viewport reads it off the root's assembly-mesh, `asm-1/c1`) as the path a Part
/// that is focused at [focus] (`AssemblyFocusStack.currentOccurrencePath`, from the root) knows it by: a mate, a measure or a preview posted
/// to the focused Part names occurrences relative to that Part (`c1`), and the backend answers `422 occurrence_not_found` for a path that
/// starts at the root. A path under [focus] loses [focus]'s segments; a path equal to [focus] is the focused Part's own geometry (`''`);
/// `''` already means that and stays `''`; with no focus the path is unchanged. A path that is not under [focus] (a peer or a parent of
/// the focused occurrence: nothing there can be picked while focused) is `null`: the caller refuses it rather than send it.
String? occurrencePathRelativeToFocus(String path, List<String> focus) {
  if (path.isEmpty || focus.isEmpty) return path;
  final segments = path.split('/');
  if (segments.length < focus.length) return null;
  for (var i = 0; i < focus.length; i++) {
    if (segments[i] != focus[i]) return null;
  }
  return segments.sublist(focus.length).join('/');
}

/// The top-level Occurrence a Mate reference belongs to. A reference into a
/// sub-assembly is the `/`-joined path the assembly-mesh reports
/// (`outer/inner`, [SelectionEntityRef.occurrenceId]); the first segment is
/// the Occurrence of the focused Part that carries it - the one that is
/// driven, deleted or counted as mated. `''` (the focused Part's own root
/// content) and a plain id come back unchanged.
String topLevelOccurrenceId(String occurrenceId) {
  final slash = occurrenceId.indexOf('/');
  return slash == -1 ? occurrenceId : occurrenceId.substring(0, slash);
}

/// The occurrence whose POSE a Mate reference depends on: [topLevelOccurrenceId] with a pattern-copy segment
/// (`A#pattern:P:1`) folded to its source `A` - the client mirror of the backend's `mate_ref_drivers`. A copy is a fixed
/// function of its source's pose, so a mate on a copy is, for "is this part mated" and for the solver's graph, a mate on its
/// source (the mated part FOLLOWS the copy when the source moves or the pattern changes).
String mateDrivingOccurrenceId(String occurrenceId) {
  final top = topLevelOccurrenceId(occurrenceId);
  final at = top.indexOf('#pattern:');
  return at < 0 ? top : top.substring(0, at);
}
