/// Which side each picked Line / Arc of an Offset goes to, for the live preview.
///
/// The server keeps a connected chain on one side, whichever way its Lines happen to have been drawn (bug report 2026-12-29); the preview has to
/// show the same. This is the preview's own small copy of that rule. Every member gets a factor for the typed distance: +1 is the way the entity
/// is offset by itself (left of a Line's start to end, a larger radius for an Arc), -1 the opposite way.
library;

/// One picked Line or Arc: the corner it starts at, the corner it ends at. Two members meet where a corner id is the same.
typedef OffsetChainMember = ({String id, String startCorner, String endCorner, bool isArc});

/// The factor per member id. The first Line in each connected chain (in the order given), or its first Arc if it has no Line, has +1.
/// Members are connected at a corner that exactly two of them share; at a branch there is no one side to carry on.
Map<String, int> offsetChainSides(List<OffsetChainMember> members) {
  final atCorner = <String, List<OffsetChainMember>>{};
  for (final member in members) {
    atCorner.putIfAbsent(member.startCorner, () => []).add(member);
    atCorner.putIfAbsent(member.endCorner, () => []).add(member);
  }

  final sides = <String, int>{};
  // `forward`: the walk goes through the member from its start to its end. `left`: the offset is on the left of the walk. An Arc turns to its left
  // from start to end (counter-clockwise), so its left is its inside.
  void walk(OffsetChainMember from, {required bool forward, required bool left}) {
    final pending = [(from, forward)];
    while (pending.isNotEmpty) {
      final (member, forward) = pending.removeLast();
      if (sides.containsKey(member.id)) continue;
      sides[member.id] = (forward == left) == member.isArc ? -1 : 1;
      for (final (corner, leaving) in [(member.endCorner, forward), (member.startCorner, !forward)]) {
        final meeting = atCorner[corner]!;
        if (meeting.length != 2 || meeting[0].id == meeting[1].id) continue;
        final next = meeting[0].id == member.id ? meeting[1] : meeting[0];
        // Leaving `member` here, the walk enters `next`; arriving in `member` here, it came out of `next`.
        pending.add((next, leaving ? next.startCorner == corner : next.endCorner == corner));
      }
    }
  }

  for (final member in [...members.where((m) => !m.isArc), ...members.where((m) => m.isArc)]) {
    if (!sides.containsKey(member.id)) walk(member, forward: true, left: !member.isArc);
  }
  return sides;
}
