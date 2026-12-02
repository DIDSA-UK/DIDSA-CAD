import 'dart:async';
import 'dart:ui' show Offset;

import '../api/document_api_client.dart' show AssemblyOccurrenceInstanceDto, BodyMeshDto, MateDto;
import '../assembly/occurrence_visibility.dart' show mateDrivingOccurrenceId;
import 'selection_hit_test.dart' show SelectionEntityKind, SelectionEntityRef;

/// C4 (#12): what hovering a tree row lights in the viewport, separate from the Select Other override ([PartViewport.highlightOverride] dims
/// everything else; this only lights). [instanceKeys] are placed instances (joined full `occurrencePath`s), each lit whole; [entities] are
/// what a live feature row made (bodies, surfaces, curves). Equal when both sets are equal, so a row that reports the same hover twice
/// changes nothing.
class ViewportTreeHover {
  final Set<String> instanceKeys;
  final Set<SelectionEntityRef> entities;
  const ViewportTreeHover({this.instanceKeys = const {}, this.entities = const {}});

  bool get isEmpty => instanceKeys.isEmpty && entities.isEmpty;

  @override
  bool operator ==(Object other) =>
      other is ViewportTreeHover && _setEq(instanceKeys, other.instanceKeys) && _setEq(entities, other.entities);

  @override
  int get hashCode => Object.hash(Object.hashAllUnordered(instanceKeys), Object.hashAllUnordered(entities));

  static bool _setEq<T>(Set<T> a, Set<T> b) => identical(a, b) || (a.length == b.length && a.containsAll(b));
}

/// C4 (#12): [keys] without the placed instances [instances] say are hidden. A hidden part is not drawn, so a hover must not light a ghost
/// of it; an instance the list does not know stays in (it lights nothing either, there is nothing to find). The list the viewport is given
/// marks every descendant of a hidden sub-assembly hidden itself (the host's display list does), so no ancestor check is needed here.
Set<String> shownInstanceKeys(Set<String> keys, List<AssemblyOccurrenceInstanceDto> instances) {
  final hidden = {
    for (final i in instances)
      if (i.hidden) i.occurrencePath.join('/'),
  };
  return hidden.isEmpty ? keys : keys.difference(hidden);
}

/// C10 (C4-3): whether the bodies a tree hover lights changed between two lists of the viewport's bodies. The host hands over a fresh list
/// on every rebuild, holding the same body objects: only a body the hover's entities name that is another object (or is gone, or came) counts.
/// A hover of placed instances alone lights no body of this list.
bool treeHoverBodiesChanged(ViewportTreeHover hover, List<BodyMeshDto> before, List<BodyMeshDto> after) {
  if (identical(before, after) || hover.entities.isEmpty) return false;
  BodyMeshDto? find(List<BodyMeshDto> list, String id) {
    for (final b in list) {
      if (b.bodyId == id) return b;
    }
    return null;
  }

  for (final e in hover.entities) {
    if (e.bodyId.isEmpty) continue;
    if (!identical(find(before, e.bodyId), find(after, e.bodyId))) return true;
  }
  return false;
}

/// C4 (#12): passes a value on at most once per [window], the newest one last, so a pointer moving over the viewport does not rebuild the
/// tree on every frame. The first value goes through at once; later ones wait for the window to end (only the newest is kept), and a value
/// equal to the one last passed on is dropped.
class HoverThrottle<T> {
  HoverThrottle(this.sink, {this.window = const Duration(milliseconds: 60)});

  final void Function(T value) sink;
  final Duration window;

  Timer? _timer;
  bool _hasLast = false;
  T? _last;
  bool _hasPending = false;
  T? _pending;

  bool _disposed = false;

  void push(T value) {
    if (_disposed) return;
    if (_timer == null) {
      _emit(value);
      _timer = Timer(window, _windowEnded);
    } else {
      _hasPending = true;
      _pending = value;
    }
  }

  void _windowEnded() {
    _timer = null;
    if (!_hasPending) return;
    final value = _pending as T;
    _hasPending = false;
    _pending = null;
    if (!_hasLast || _last != value) {
      _emit(value);
      _timer = Timer(window, _windowEnded);
    }
  }

  void _emit(T value) {
    if (_hasLast && _last == value) return;
    _hasLast = true;
    _last = value;
    sink(value);
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _hasPending = false;
  }
}

/// X4 (C4-7): what hovering a mate row lights. Each reference that names a face, edge or vertex lights exactly that (by its full path: the
/// mate's owner level, then the reference's own occurrence path), through the entities the selection draws. A reference with no sub-shape
/// (a plane, a point, a Width mid-plane) or one the backend says is lost lights its component, as the row did before.
///
/// [owner] is the path of the Part that holds the mate, from the tree's root; [fullPath] adds the tree root's own path (the viewport's
/// instances are root-based); [instanceKeysUnder] turns component paths (from the tree's root) into the placed instances they cover. A
/// reference with an empty occurrence is the owner's own geometry: `''` at the focused level (the viewport draws it as its own), the
/// owner's placement below it.
ViewportTreeHover mateHoverLight(
  MateDto mate, {
  required List<String> owner,
  required List<String> Function(List<String> path) fullPath,
  required Set<String> Function(Iterable<List<String>> paths) instanceKeysUnder,
}) {
  final entities = <SelectionEntityRef>{};
  final components = <List<String>>[];
  for (var i = 0; i < mate.references.length; i++) {
    final ref = mate.references[i];
    final sub = ref.subshapeRef;
    final kind = switch (sub?.shapeType) {
      'face' => SelectionEntityKind.face,
      'edge' => SelectionEntityKind.edge,
      'vertex' => SelectionEntityKind.vertex,
      _ => null,
    };
    final lost = mate.lostReferences.any((path) => path.startsWith('references[$i].'));
    if (sub != null && kind != null && !lost) {
      final occurrence = ref.occurrenceId.isNotEmpty
          ? fullPath([...owner, ...ref.occurrenceId.split('/')]).join('/')
          : owner.isEmpty
              ? ''
              : fullPath(owner).join('/');
      entities.add(SelectionEntityRef(kind: kind, bodyId: sub.bodyId, id: sub.index, occurrenceId: occurrence));
      continue;
    }
    for (final id in [ref.occurrenceId, if (ref.midplane?.bOccurrenceId != null) ref.midplane!.bOccurrenceId!]) {
      final top = mateDrivingOccurrenceId(id);
      if (top.isNotEmpty) components.add([...owner, top]);
    }
  }
  return ViewportTreeHover(instanceKeys: components.isEmpty ? const {} : instanceKeysUnder(components), entities: entities);
}

/// X4 (F4): whether the pointer hover draws its overlay on [hovered]. Not on an entity that is already selected: the two overlays sit on the
/// same triangles, and two coplanar translucent meshes flicker as the hover node is rebuilt on every move. The selected look wins.
bool hoverOverlayWanted(SelectionEntityRef hovered, Set<SelectionEntityRef> selected) => !selected.contains(hovered);

/// X4 (C10-4): whether the hover hit kept from before the pointer left the viewport still holds when it comes back at [enteredAt]. The hit
/// was computed for the pointer's last position ([exitedAt], the exit event's own, a few pixels of slack either side); a pointer that re-enters somewhere else (a menu closed and it was moved
/// meanwhile, a window switch) is not over that entity, so the hit is dropped until the first move recomputes it. Unknown positions keep the hit.
bool hoverHitSurvivesEnter({required Offset? exitedAt, required Offset enteredAt}) =>
    exitedAt == null || (enteredAt - exitedAt).distance <= 6.0;
