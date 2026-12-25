/// What a point or a line of a 3D sketch can be held to of the part, by hand.
library;

import 'dart:convert';

import 'geometry.dart';
import 'sketch_3d_state.dart';
import 'targets.dart';

/// "a corner of the part": what was tapped there.
String partWords(Caught to) => switch (to.partPoint?.kind) {
      PartPointKind.corner => 'a corner of the part',
      PartPointKind.centre => 'the centre of a round edge',
      PartPointKind.middle => 'the middle of an edge',
      null => to.face != null ? 'a flat face' : 'an edge of the part',
    };

bool samePart(Sketch3DPart? a, Sketch3DPart? b) => jsonEncode(a) == jsonEncode(b);

/// The relation or size to the part that is selected by itself: tapping something of the part offers to put it on that instead.
({String id, List<String> points, List<String> lines, double? value})? toReplace(Sketch3DState state, Set<String> selection) {
  if (selection.length != 1) return null;
  if (state.relationById(selection.single) case final r? when r.part != null) return (id: r.id, points: r.points, lines: r.lines, value: null);
  if (state.sizeById(selection.single) case final z? when z.part != null) return (id: z.id, points: z.points, lines: z.lines, value: z.value);
  return null;
}

/// The relations and sizes that [points] and [lines] can be given to what was tapped, [to]. Those that are there already are left out, and all
/// where nothing can move any more ([isFree]). [value]: for a size that takes the place of another.
({List<Sketch3DRelation> relations, List<Sketch3DSize> sizes}) offeredToPart(Sketch3DState state, List<String> points, List<String> lines, Caught to,
    {bool Function(String pointId)? isFree, double? value}) {
  final relations = <Sketch3DRelation>[], sizes = <Sketch3DSize>[];
  void relate(String kind, Sketch3DPart part, {List<String> points = const [], List<String> lines = const []}) {
    bool same(List<String> a, List<String> b) => a.length == b.length && a.toSet().containsAll(b);
    if (state.relations.any((r) => r.kind == kind && samePart(r.part, part) && same(r.points, points) && same(r.lines, lines))) return;
    relations.add(Sketch3DRelation(kind: kind, points: points, lines: lines, part: part));
  }

  final ends = [for (final id in lines) if (state.lineById(id) case final l?) ...[l.a, l.b]];
  final all = {...points, ...ends};
  if (all.isEmpty || isFree != null && !all.any((id) => id != originId && isFree(id))) return (relations: relations, sizes: sizes);
  final onePoint = lines.isEmpty && points.length == 1 && points.single != originId;
  if (to.partPoint case final p?) {
    if (onePoint) relate('follow', p.part, points: points);
  } else if (to.piece?.edge case final e?) {
    if (onePoint) relate('on_edge', Sketch3DPart(edge: e.ref), points: points);
  } else if (to.face case final f?) {
    final part = Sketch3DPart(plane: f.plane);
    // The origin can not be brought there.
    if (!all.contains(originId)) relate('in_plane', part, points: [...all]);
    if (points.isEmpty && lines.length == 1) {
      relate('beside', part, lines: lines);
      relate('square_to', part, lines: lines);
    }
    if (onePoint && !state.sizes.any((z) => z.kind == 'to_plane' && samePart(z.part, part) && z.points.single == points.single)) {
      final now = value ?? (state.placeOf(points.single)! - f.at).dot(f.normal).abs();
      if (now > samePlace) sizes.add(Sketch3DSize(kind: 'to_plane', points: points, part: part, value: now));
    }
  }
  return (relations: relations, sizes: sizes);
}
