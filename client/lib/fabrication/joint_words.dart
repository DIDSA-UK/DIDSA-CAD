import 'dart:math' as math;

import 'package:vector_math/vector_math.dart' as vm;

import 'fabrication_state.dart';

/// A line as the frame has it: from its `a` to its `b`.
typedef Segment = (vm.Vector3, vm.Vector3);

/// Which way a line runs, in words. The app is Y up.
String wayWords(vm.Vector3 way) {
  final w = way.normalized();
  bool along(double part) => part.abs() > 0.99985; // one degree
  if (along(w.y)) return 'Upright';
  if (along(w.x)) return 'Level, along X';
  if (along(w.z)) return 'Level, along Z';
  return w.y.abs() < 0.01745 ? 'Level' : 'Sloping';
}

/// The members of one frame with their lines and their sections: what the names of joints, and which are alike, go by.
class FrameLayout {
  /// [lineOf]: a member's line in its sketch. For one that is not in view the ends of its piece have to do, which for a bent one are those
  /// of the whole of it.
  FrameLayout(this.answer, {Segment? Function(String member)? lineOf}) : _lineOf = lineOf ?? ((_) => null) {
    for (final m in answer.members) {
      for (final id in m.lineIds) {
        _pieces.putIfAbsent(id, () => []).add(m);
      }
    }
  }

  final FabricationAnswer answer;
  final Segment? Function(String member) _lineOf;
  final Map<String, List<FrameMember>> _pieces = {};
  late final FabricationState state = answer.state;

  /// Every line that is a member.
  Iterable<String> get memberIds => _pieces.keys;

  /// The pieces that the line [member] is in: two or more when others cut it in two.
  List<FrameMember> piecesOf(String member) => _pieces[member] ?? const [];

  /// The lines of the piece that [member] is in, itself among them.
  List<String> lineIdsOf(String member) => _pieces[member]?.first.lineIds ?? [member];

  Segment? segmentOf(String member) {
    if (_lineOf(member) case final line?) return line;
    final pieces = _pieces[member];
    return pieces == null ? null : (pieces.first.start, pieces.last.end);
  }

  SteelSection? sectionOf(String member) {
    final piece = _pieces[member]?.first;
    return piece == null ? null : state.sectionByKey(piece.section)?.choice.section;
  }

  /// Which way the member of [end] runs from the joint; for one that goes on past it, from its `a` to its `b`.
  vm.Vector3? _wayFrom(String end) {
    final line = segmentOf(memberOfEnd(end));
    if (line == null) return null;
    final way = line.$2 - line.$1;
    if (way.length2 < 1e-12) return null;
    way.normalize();
    return end.endsWith(':b') ? -way : way;
  }

  /// The two members of [joint] go on in one line.
  bool inLine(FrameJoint joint) {
    if (joint.ends.length != 2 || joint.ends.any((e) => e.endsWith(':on'))) return false;
    final a = _wayFrom(joint.ends[0]), b = _wayFrom(joint.ends[1]);
    return a != null && b != null && a.dot(b) < -math.cos(5 * math.pi / 180);
  }

  /// "SHS 50x50x3, upright".
  String memberWords(String member) {
    final line = segmentOf(member);
    return [
      if (sectionOf(member)?.name case final name?) name,
      if (line != null) wayWords(line.$2 - line.$1).toLowerCase(),
    ].join(', ');
  }

  /// "along X runs in": what is said of the others where only [ends] are mitred; null when they are all of [joint].
  String? _runsIn(FrameJoint joint, List<String> ends) {
    final others = [for (final e in joint.ends) if (!ends.contains(e)) memberOfEnd(e)];
    if (ends.isEmpty || others.isEmpty) return null;
    String? way(String member) {
      final line = segmentOf(member);
      if (line == null) return null;
      final words = wayWords(line.$2 - line.$1).split(', ').last;
      return words.startsWith('along') ? words : words.toLowerCase();
    }

    final its = way(others.first);
    final only = others.length == 1 && its != null && joint.memberIds.where((m) => way(m) == its).length == 1;
    return only ? '$its runs in' : 'the other${others.length == 1 ? ' runs' : 's run'} in';
  }

  /// What the way [kind] is called at [joint]. [order] and [ends]: of the option it is for.
  String kindWords(FrameJoint joint, String kind, [List<String>? order, List<String> ends = const []]) {
    switch (kind) {
      case 'mitre':
        if (_runsIn(joint, ends) case final others?) return 'Mitre, $others';
        return inLine(joint) ? 'Butt' : 'Mitre';
      case 'flat':
        return 'Flat';
      case 'cope':
        return 'Cope';
      case 'bend':
        return 'Bent';
      case 'open':
        return 'Open';
      case 'through':
        final members = joint.memberIds;
        if (order == null || order.isEmpty || members.length != 2) return 'One runs through';
        final first = order.first, other = members.firstWhere((m) => m != first, orElse: () => first);
        final a = segmentOf(first), b = segmentOf(other);
        if (a != null && b != null) {
          final up = wayWords(a.$2 - a.$1) == 'Upright';
          if (up != (wayWords(b.$2 - b.$1) == 'Upright')) return up ? 'Upright runs through' : '${wayWords(a.$2 - a.$1).split(',').first} runs through';
        }
        final name = sectionOf(first)?.name;
        if (name != null && name != sectionOf(other)?.name) return '$name runs through';
        return first == members.first ? 'This runs through' : 'The other runs through';
      default:
        return kind;
    }
  }

  // --- Joints that are alike ---

  /// Every other joint like [joint], with whose end takes the place of each of its ends. Alike: the same sections, as many ends, of the same
  /// sort, and the same angles between them to a degree.
  List<({FrameJoint joint, Map<String, String> ends})> like(FrameJoint joint) => [
        for (final other in answer.joints)
          if (!_same(other, joint))
            if (_match(joint.ends, other.ends) case final ends?) (joint: other, ends: ends),
      ];

  static bool _same(FrameJoint a, FrameJoint b) => a.ends.toSet().containsAll(b.ends) && a.ends.length == b.ends.length;

  static const double _degree = math.pi / 180;

  // Of a member that goes on there is no saying which way it runs.
  static double _angle(vm.Vector3 a, vm.Vector3 b, bool goesOn) {
    final angle = math.acos(a.dot(b).clamp(-1.0, 1.0));
    return goesOn ? math.min(angle, math.pi - angle) : angle;
  }

  /// The ends of [there] in the places of those of [here]; null when they are not alike. There may be many ways, all as good for the angles:
  /// then the uprights go together, then those that run the same way in the room (either way along it), then the ones that lie the same way
  /// round.
  Map<String, String>? _match(List<String> here, List<String> there) {
    if (here.length != there.length) return null;
    final n = here.length;
    bool on(String end) => end.endsWith(':on');
    final a = [for (final e in here) _wayFrom(e)].nonNulls.toList(), b = [for (final e in there) _wayFrom(e)].nonNulls.toList();
    if (a.length < n || b.length < n) return null;
    final sectionsA = [for (final e in here) sectionOf(memberOfEnd(e))], sectionsB = [for (final e in there) sectionOf(memberOfEnd(e))];

    List<int>? best;
    var bestScore = (double.infinity, double.infinity, 1);
    final taken = <int>[];
    void score() {
      var upright = 0.0, room = 0.0;
      for (var i = 0; i < n; i++) {
        final p = a[i], q = b[taken[i]];
        upright += (p.y.abs() - q.y.abs()).abs();
        room += (p.x.abs() - q.x.abs()).abs() + (p.z.abs() - q.z.abs()).abs();
      }
      var turned = 0;
      if (n >= 3) {
        final p = a[0].cross(a[1]).dot(a[2]), q = b[taken[0]].cross(b[taken[1]]).dot(b[taken[2]]);
        turned = p * q < -1e-6 ? 1 : 0;
      }
      // Rounded, so that what the numbers of a sketch are out by does not decide. "The same way" is to a degree, or not at all.
      final found = ((upright * 50).roundToDouble(), room < 0.04 * n ? 0.0 : 1.0, turned);
      final (u, r, t) = bestScore;
      if (found.$1 < u || found.$1 == u && (found.$2 < r || found.$2 == r && found.$3 < t)) {
        best = [...taken];
        bestScore = found;
      }
    }

    // At a hub of many equal members there are too many ways to try them all.
    var tries = 0;
    void place(int i) {
      if (i == n) return score();
      for (var j = 0; j < n && tries < 20000; j++) {
        if (taken.contains(j) || on(here[i]) != on(there[j]) || sectionsA[i] != sectionsB[j]) continue;
        var fits = true;
        for (var k = 0; k < i && fits; k++) {
          tries++;
          final goesOn = on(here[i]) || on(here[k]);
          fits = (_angle(a[i], a[k], goesOn) - _angle(b[j], b[taken[k]], goesOn)).abs() <= _degree;
        }
        if (!fits) continue;
        taken.add(j);
        place(i + 1);
        taken.removeLast();
      }
    }

    place(0);
    return best == null ? null : {for (var i = 0; i < n; i++) here[i]: there[best![i]]};
  }

  /// [state] with [joint] made as [choice] says and, when [also] is not empty, each of [also] made like it.
  static FabricationState apply(
      FabricationState state, FrameJoint joint, JointChoice choice, List<({FrameJoint joint, Map<String, String> ends})> also) {
    var next = state.withJoint(choice, at: joint.ends);
    for (final one in also) {
      final members = {for (final e in one.ends.entries) memberOfEnd(e.key): memberOfEnd(e.value)};
      next = next.withJoint(JointChoice({
        ...choice.json,
        'ends': [for (final e in choice.ends) one.ends[e] ?? e],
        'order': choice.order == null ? null : [for (final m in choice.order!) members[m] ?? m],
      }), at: one.joint.ends);
    }
    return next;
  }

  // --- A bent piece ---

  /// The lines of the piece that [member] is in, and whether each runs the other way along it than [member] does. What is chosen for one of
  /// them must be chosen for all, or they are no longer one piece.
  Map<String, bool> alongPiece(String member) {
    final lines = lineIdsOf(member);
    final against = {member: false};
    if (lines.length == 1) return against;
    final corners = [
      for (final j in answer.joints)
        if (j.kind == 'bend')
          [for (final e in j.ends) if (lines.contains(memberOfEnd(e))) e],
    ];
    for (var grown = true; grown;) {
      grown = false;
      for (final ends in corners) {
        if (ends.length != 2) continue;
        for (final (one, other) in [(ends[0], ends[1]), (ends[1], ends[0])]) {
          final from = memberOfEnd(one), to = memberOfEnd(other);
          if (!against.containsKey(from) || against.containsKey(to)) continue;
          // End to start they run the same way; two ends or two starts, against each other.
          final headOn = one.split(':').last == other.split(':').last;
          against[to] = against[from]! != headOn;
          grown = true;
        }
      }
    }
    for (final id in lines) {
      against.putIfAbsent(id, () => false);
    }
    return against;
  }
}
