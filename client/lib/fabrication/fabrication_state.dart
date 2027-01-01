import 'dart:convert' show utf8;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../api/document_api_client.dart' show MaterialAssignmentDto, MeshDto, PathRefDto, SubShapeRefDto;

/// Whether two decoded JSON values say the same.
bool sameJson(Object? a, Object? b) {
  if (a is Map && b is Map) return a.length == b.length && a.keys.every((k) => b.containsKey(k) && sameJson(a[k], b[k]));
  if (a is List && b is List) return a.length == b.length && Iterable<int>.generate(a.length).every((i) => sameJson(a[i], b[i]));
  return a == b;
}

/// The classes below hold the JSON they were read from, so that what a newer server adds to it goes back unchanged. None is ever changed
/// in place.
@immutable
abstract class _Json {
  const _Json(this.json);

  final Map<String, dynamic> json;

  @override
  bool operator ==(Object other) => other.runtimeType == runtimeType && sameJson(json, (other as _Json).json);

  // Equal ones differ in nothing this looks at.
  @override
  int get hashCode => Object.hash(runtimeType, json['id'] ?? json['key'] ?? json['name'], json.length);
}

/// The shape of a section, as the catalogue lists it or typed: what a fabrication stores.
class SteelSection extends _Json {
  const SteelSection(super.json);

  factory SteelSection.of({
    required String key,
    required String family,
    required String name,
    required String? standard,
    required String shape,
    required Map<String, double> dims,
    String source = 'catalogue',
    Map<String, dynamic>? outline,
  }) =>
      SteelSection({
        'key': key,
        'family': family,
        'name': name,
        'standard': standard,
        'shape': shape,
        'dims': dims,
        'source': source,
        'outline': outline,
      });

  String get key => json['key'] as String? ?? '';
  String get family => json['family'] as String? ?? '';
  String get name => json['name'] as String? ?? '';
  String get standard => json['standard'] as String? ?? '';
  String get shape => json['shape'] as String? ?? '';
  String get source => json['source'] as String? ?? 'catalogue';

  /// In mm.
  Map<String, double> get dims =>
      {for (final e in ((json['dims'] as Map?) ?? const {}).entries) e.key as String: (e.value as num).toDouble()};

  /// Of shape `own` only: its loops of lines and arcs, and where the origin of the sketch is in them.
  Map<String, dynamic>? get outline => json['outline'] as Map<String, dynamic>?;
}

/// A section with the material it is bought in.
@immutable
class SectionChoice {
  const SectionChoice(this.section, this.material);

  final SteelSection section;
  final MaterialAssignmentDto? material;

  Map<String, dynamic> toJson() => {'section': section.json, 'material': material?.toJson()};

  factory SectionChoice.fromJson(Map<String, dynamic> json) => SectionChoice(
        SteelSection(json['section'] as Map<String, dynamic>),
        json['material'] is Map<String, dynamic> ? MaterialAssignmentDto.fromJson(json['material'] as Map<String, dynamic>) : null,
      );

  @override
  bool operator ==(Object other) =>
      other is SectionChoice && other.section == section && sameJson(other.material?.toJson(), material?.toJson());

  @override
  int get hashCode => Object.hash(section, material?.materialId);
}

/// A section of a fabrication: what its lines name by [key].
class FrameSection extends _Json {
  const FrameSection(super.json);

  String get key => json['key'] as String;
  SectionChoice get choice => SectionChoice.fromJson(json);
}

/// What a tap in the view is on: a straight line of a sketch, or a straight edge of a body.
@immutable
class FrameLine {
  /// [lineId]: a pattern's copy by its row and column ([steadyLineId]). [sketchId]: of a 2D sketch.
  const FrameLine.ofSketch({required String this.sketchFeatureId, this.sketchId, required String this.lineId})
      : bodyId = null,
        edge = null;

  const FrameLine.ofEdge({required String this.bodyId, required int this.edge})
      : sketchFeatureId = null,
        sketchId = null,
        lineId = null;

  final String? sketchFeatureId;
  final String? sketchId;
  final String? lineId;
  final String? bodyId;
  final int? edge;

  /// The same for this and a [FrameSource] that names it.
  String get key => bodyId != null ? _edgeKey(bodyId, edge) : _lineKey(sketchId ?? sketchFeatureId, lineId);

  PathRefDto get ref => bodyId != null
      ? PathRefDto.edge(SubShapeRefDto(bodyId: bodyId!, shapeType: 'edge', index: edge!))
      : sketchId != null
          ? PathRefDto.sketchEntity(sketchId: sketchId!, entityType: 'line', entityId: lineId!)
          : PathRefDto.sketch3DLine(featureId: sketchFeatureId!, lineId: lineId!);

  /// The member a line of a sketch makes. An edge's goes by its source: [memberIdOf].
  String get memberId => memberIdOf('$sketchFeatureId/$lineId');

  @override
  bool operator ==(Object other) => other is FrameLine && other.key == key && other.sketchFeatureId == sketchFeatureId;

  @override
  int get hashCode => key.hashCode;
}

String _lineKey(String? sketch, String? line) => '$sketch/$line';
String _edgeKey(String? body, int? edge) => 'edge:$body/$edge';

/// The server's rule (`docs/fabrications-worker-briefs.md`, "Member ids").
String memberIdOf(String of) => 'm${sha1.convert(utf8.encode(of)).toString().substring(0, 12)}';

/// A pattern's copy is `<pattern>#<number>#<line>` in the 3D view; a fabrication names it by its row and column, since the number moves when
/// [count2] of the pattern changes.
String steadyLineId(String lineId, Map<String, int> count2) {
  final parts = lineId.split('#');
  if (parts.length < 3) return lineId;
  final number = int.tryParse(parts[1]);
  final columns = count2[parts[0]];
  if (number == null || columns == null || columns < 1) return lineId;
  return [parts[0], '${number ~/ columns},${number % columns}', ...parts.skip(2)].join('#');
}

/// One of the lines a fabrication is made of, or a whole sketch of them.
class FrameSource extends _Json {
  const FrameSource(super.json);

  factory FrameSource.line(String id, String section, FrameLine line) =>
      FrameSource({'id': id, 'section': section, 'line': line.ref.toJson()});

  factory FrameSource.wholeSketch(String id, String section, String sketchFeatureId, {List<String> except = const []}) =>
      FrameSource({'id': id, 'section': section, 'sketch_feature_id': sketchFeatureId, 'except': except});

  String get id => json['id'] as String;

  /// The [FrameSection.key].
  String get section => json['section'] as String;

  /// Null for a whole sketch.
  PathRefDto? get line => json['line'] is Map<String, dynamic> ? PathRefDto.fromJson(json['line'] as Map<String, dynamic>) : null;

  /// The sketch taken whole; null for one line.
  String? get sketchFeatureId => json['line'] == null ? json['sketch_feature_id'] as String? : null;
  bool get isWholeSketch => sketchFeatureId != null;

  /// Lines of the whole sketch that are no members.
  List<String> get except => [for (final id in (json['except'] as List?) ?? const []) id as String];

  /// [FrameLine.key]; null for a whole sketch.
  String? get lineKey {
    final line = this.line;
    if (line == null) return null;
    final edge = line.edgeRef;
    if (edge != null) return _edgeKey(edge.bodyId, edge.index);
    return _lineKey(line.sketchId ?? line.sketch3DFeatureId, line.entityId ?? line.sketch3DLineId);
  }

  FrameSource withExcept(List<String> except) => FrameSource({...json, 'except': except});
}

/// What is chosen for one member. What is not chosen is as if it were not there.
class MemberChoice extends _Json {
  const MemberChoice(super.json);

  /// The [FrameSection.key]; null for that of its source.
  String? get section => json['section'] as String?;

  /// In degrees, counterclockwise as seen from the end the line runs to.
  double get turn => _number(json['turn']);
  bool get mirror => json['mirror'] as bool? ?? false;

  /// Where the line runs in the section: 1 to 9 as on a phone's keys, `centroid` or `origin`.
  Object get anchor => json['anchor'] ?? 5;

  /// From there, in mm along the section's own axes.
  vm.Vector2 get shift => switch (json['shift']) {
        [final num x, final num y] => vm.Vector2(x.toDouble(), y.toDouble()),
        _ => vm.Vector2.zero(),
      };

  MemberChoice withSection(String? key) => MemberChoice({...json, 'section': key});

  /// Kept from 0 up to 360.
  MemberChoice withTurn(double degrees) => MemberChoice({...json, 'turn': degrees % 360});
  MemberChoice withMirror(bool on) => MemberChoice({...json, 'mirror': on});
  MemberChoice withPlace(Object anchor, [vm.Vector2? shift]) => MemberChoice({
        ...json,
        'anchor': anchor,
        'shift': [shift?.x ?? 0.0, shift?.y ?? 0.0],
      });
}

double _number(Object? v) => (v as num?)?.toDouble() ?? 0;

/// `<member>` of `<member>:a`, `<member>:b` or `<member>:on`.
String memberOfEnd(String end) => end.substring(0, end.lastIndexOf(':'));

/// Whether choices for [a] and [b] are for one corner: an end is at one only, but the way along a member (":on") can be at several.
bool _sameCorner(List<String> a, List<String> b) {
  final both = a.toSet().intersection(b.toSet());
  return both.length > 1 || both.any((end) => !end.endsWith(':on'));
}

bool _sameEnds(Iterable<String> a, Iterable<String> b) => setEquals(a.toSet(), b.toSet());

/// What is chosen for the ends of members that meet.
class JointChoice extends _Json {
  const JointChoice(super.json);

  /// [radius] of a bend: null is that of the sketch. [gap]: null is the frame's.
  factory JointChoice.of({required List<String> ends, required String kind, List<String>? order, double? radius, double? gap}) =>
      JointChoice({'ends': ends, 'kind': kind, 'order': order, 'radius': radius, 'gap': gap});

  List<String> get ends => [for (final e in json['ends'] as List) e as String];
  String get kind => json['kind'] as String;
  List<String>? get order => (json['order'] as List?)?.cast<String>();
  double? get radius => (json['radius'] as num?)?.toDouble();
  double? get gap => (json['gap'] as num?)?.toDouble();
}

/// A sketch, for taking all its lines.
typedef FrameSketch = ({String featureId, String? sketchId});

/// All that a fabrication stores, and what the server takes whole with each change.
class FabricationState extends _Json {
  const FabricationState(super.json);

  static const FabricationState empty = FabricationState({'sections': <Object>[], 'sources': <Object>[], 'members': <String, dynamic>{}, 'joints': <Object>[], 'gap': 0.0});

  List<FrameSection> get sections => [for (final s in (json['sections'] as List?) ?? const []) FrameSection(s as Map<String, dynamic>)];
  List<FrameSource> get sources => [for (final s in (json['sources'] as List?) ?? const []) FrameSource(s as Map<String, dynamic>)];
  Map<String, dynamic> get members => (json['members'] as Map<String, dynamic>?) ?? const {};
  List<JointChoice> get joints => [for (final j in (json['joints'] as List?) ?? const []) JointChoice(j as Map<String, dynamic>)];

  /// Left open at every joint that has none of its own, in mm.
  double get gap => _number(json['gap']);
  bool get isEmpty => ((json['sources'] as List?) ?? const []).isEmpty;

  FrameSection? sectionByKey(String key) => sections.where((s) => s.key == key).firstOrNull;

  FabricationState _with({List<FrameSection>? sections, List<FrameSource>? sources, Map<String, dynamic>? members, List<JointChoice>? joints}) =>
      FabricationState({
        ...json,
        if (joints != null) 'joints': [for (final j in joints) j.json],
        if (sections != null) 'sections': [for (final s in sections) s.json],
        if (sources != null) 'sources': [for (final s in sources) s.json],
        if (members != null) 'members': members,
      });

  /// With [choice] among the sections, and its key: that of an equal one if there is one.
  (FabricationState, String) withSection(SectionChoice choice) {
    final all = sections;
    for (final s in all) {
      if (s.choice == choice) return (this, s.key);
    }
    final used = {for (final s in all) s.key};
    var n = 1;
    while (used.contains('s$n')) {
      n++;
    }
    return (_with(sections: [...all, FrameSection({'key': 's$n', ...choice.toJson()})]), 's$n');
  }

  /// Without the sections that no line and no member uses.
  FabricationState _tidied() {
    final used = {
      for (final s in sources) s.section,
      for (final m in members.values)
        if (m is Map && m['section'] is String) m['section'] as String,
    };
    final kept = [for (final s in sections) if (used.contains(s.key)) s];
    return kept.length == sections.length ? this : _with(sections: kept);
  }

  /// Adds [lines] in [choice]; those that are in already stay as they are. [newId] makes the id of a source.
  FabricationState withLines(Iterable<FrameLine> lines, SectionChoice choice, String Function() newId) {
    final (withIt, section) = withSection(choice);
    final sources = withIt.sources;
    final taken = LinesTaken(sources);
    final backIn = <int, Set<String>>{}; // by whole sketch
    final added = <FrameSource>[];
    for (final line in {...lines}) {
      if (taken.takes(line)) continue;
      // Taken out of a whole sketch before: in again as part of it, unless it is to have another section.
      final whole = line.sketchFeatureId == null
          ? -1
          : sources.indexWhere((s) => s.sketchFeatureId == line.sketchFeatureId && s.section == section && s.except.contains(line.lineId));
      if (whole >= 0) {
        (backIn[whole] ??= {}).add(line.lineId!);
      } else {
        added.add(FrameSource.line(newId(), section, line));
      }
    }
    if (backIn.isEmpty && added.isEmpty) return this;
    return withIt._with(sources: [
      for (final (i, s) in sources.indexed)
        backIn[i] == null ? s : s.withExcept([for (final id in s.except) if (!backIn[i]!.contains(id)) id]),
      ...added,
    ])._tidied();
  }

  /// Takes [line] out, with what was chosen for its member. What was chosen for its corners stays, for when it comes back.
  FabricationState withoutLine(FrameLine line) {
    final members = {...this.members};
    final left = <FrameSource>[];
    for (final s in sources) {
      if (s.lineKey == line.key) {
        members.remove(line.bodyId == null ? line.memberId : memberIdOf(s.id));
      } else if (s.isWholeSketch && s.sketchFeatureId == line.sketchFeatureId && !s.except.contains(line.lineId)) {
        members.remove(line.memberId);
        left.add(s.withExcept([...s.except, line.lineId!]));
      } else {
        left.add(s);
      }
    }
    return _with(sources: left, members: members)._tidied();
  }

  /// Takes out the source [id]: a lost line, or a whole sketch. [memberIds]: its members, as the server told them.
  FabricationState withoutSource(String id, {Iterable<String> memberIds = const []}) => _with(
        sources: [for (final s in sources) if (s.id != id) s],
        members: {...members}..removeWhere((member, _) => memberIds.contains(member)),
      )._tidied();

  /// The member that [line] is, or would be; null for an edge that is none.
  String? memberOfLine(FrameLine line) {
    if (line.bodyId == null) return line.memberId;
    final source = sources.where((s) => s.lineKey == line.key).firstOrNull;
    return source == null ? null : memberIdOf(source.id);
  }

  FrameSource? wholeSourceOf(String sketchFeatureId) => sources.where((s) => s.sketchFeatureId == sketchFeatureId).firstOrNull;

  /// Takes every line of [sketch], also those drawn later. Lines of it that are members already keep the section they have.
  FabricationState withWholeSketch(FrameSketch sketch, SectionChoice choice, String Function() newId) {
    final (withIt, section) = withSection(choice);
    final all = withIt.sources;
    final prefix = _lineKey(sketch.sketchId ?? sketch.featureId, '');
    bool isOfIt(FrameSource s) => s.lineKey?.startsWith(prefix) ?? false;
    final whole = wholeSourceOf(sketch.featureId);
    if (whole == null) {
      // The later source of a line wins, so the whole sketch goes before its own lines that have another section.
      final at = all.indexWhere(isOfIt);
      final first = at < 0 ? all.length : at;
      return withIt._with(sources: [
        ...all.take(first),
        FrameSource.wholeSketch(newId(), section, sketch.featureId),
        for (final s in all.skip(first)) if (!(isOfIt(s) && s.section == section)) s,
      ])._tidied();
    }
    final single = {for (final s in all) if (isOfIt(s)) s.lineKey};
    final back = [for (final id in whole.except) if (!single.contains('$prefix$id')) id];
    if (whole.section == section) {
      return withIt._with(sources: [
        for (final s in all) s.id == whole.id ? s.withExcept([for (final id in s.except) if (!back.contains(id)) id]) : s,
      ])._tidied();
    }
    if (back.isEmpty) return this;
    return withIt._with(sources: [
      ...all,
      for (final id in back)
        FrameSource.line(newId(), section, FrameLine.ofSketch(sketchFeatureId: sketch.featureId, sketchId: sketch.sketchId, lineId: id)),
    ]);
  }

  MemberChoice choiceOf(String member) => MemberChoice((members[member] as Map<String, dynamic>?) ?? const {});

  /// With [change] made to what is chosen for each of [ids].
  FabricationState withMembers(Iterable<String> ids, MemberChoice Function(String member, MemberChoice was) change) =>
      _with(members: {...members, for (final id in ids) id: change(id, choiceOf(id)).json})._tidied();

  /// Makes each of [choices]' members of that section. [sourceOf]: the source of a member, whose own section needs no choice.
  FabricationState withMemberSections(Map<String, SectionChoice> choices, String? Function(String member) sourceOf) {
    var next = this;
    final keys = <String, String>{};
    for (final e in choices.entries) {
      final (withIt, key) = next.withSection(e.value);
      next = withIt;
      keys[e.key] = key;
    }
    final own = {for (final s in next.sources) s.id: s.section};
    return next.withMembers(keys.keys, (id, was) => was.withSection(own[sourceOf(id)] == keys[id] ? null : keys[id]));
  }

  FabricationState withGap(double mm) => FabricationState({...json, 'gap': mm});

  /// The choice that is in force where [ends] meet: the server's rule (`layout.choice_for`).
  JointChoice? choiceFor(Iterable<String> ends) {
    final here = ends.toSet();
    JointChoice? best;
    var most = 1, share = 0.0;
    for (final choice in joints) {
      final own = choice.ends, there = own.where(here.contains).length;
      if (there > most || there == most && there >= 2 && there / own.length > share) (best, most, share) = (choice, there, there / own.length);
    }
    return best;
  }

  /// With [choice], in the place of those that name none but its ends. [at]: all the ends that meet there. A choice for only some of them
  /// takes the place of every choice that counts there: one that names more of them would go before it ([choiceFor]).
  FabricationState withJoint(JointChoice choice, {Iterable<String> at = const []}) {
    final ends = choice.ends.toSet(), here = at.toSet();
    final ofSome = !ends.containsAll(here);
    return _with(joints: [
      for (final j in joints)
        if (!ends.containsAll(j.ends) && !(ofSome && j.ends.where(here.contains).length > 1)) j,
      choice,
    ]);
  }

  /// Without the choices that count where [ends] meet: that corner is made the usual way.
  FabricationState withoutJoint(Iterable<String> ends) {
    final here = ends.toSet();
    return _with(joints: [for (final j in joints) if (j.ends.where(here.contains).length < 2) j]);
  }

  /// This with what was changed from [before] to [after], but nothing of the sources [not].
  FabricationState withChanges(FabricationState before, FabricationState after, {Set<String> not = const {}}) {
    final had = {for (final s in before.sources) s.id: s};
    final has = {for (final s in after.sources) s.id};
    var next = this;
    for (final id in had.keys) {
      if (!has.contains(id)) next = next.withoutSource(id);
    }
    for (final s in after.sources) {
      if (s == had[s.id] || not.contains(s.id)) continue;
      final (withIt, section) = next.withSection(after.sectionByKey(s.section)!.choice);
      final all = withIt.sources;
      final changed = FrameSource({...s.json, 'section': section});
      final at = all.indexWhere((old) => old.id == s.id);
      if (at < 0) {
        all.add(changed);
      } else {
        all[at] = changed;
      }
      next = withIt._with(sources: all);
    }
    for (final id in {...before.members.keys, ...after.members.keys}) {
      final was = before.choiceOf(id), now = after.choiceOf(id);
      if (was == now) continue;
      if (!after.members.containsKey(id)) {
        next = next._with(members: {...next.members}..remove(id));
        continue;
      }
      // Only what was changed: the server may have filled in the rest.
      var changed = {...next.choiceOf(id).json, for (final e in now.json.entries) if (!sameJson(e.value, was.json[e.key])) e.key: e.value};
      if (now.section != was.section) {
        final section = after.sectionByKey(now.section ?? '');
        final (withIt, key) = section == null ? (next, null) : next.withSection(section.choice);
        next = withIt;
        changed = {...changed, 'section': key};
      }
      next = next._with(members: {...next.members, id: changed});
    }
    if (!sameJson(before.json['joints'], after.json['joints'])) {
      final had = before.joints, has = after.joints;
      final gone = [for (final j in had) if (!has.any((other) => _sameEnds(other.ends, j.ends))) j];
      next = next._with(joints: [for (final j in next.joints) if (!gone.any((other) => _sameEnds(other.ends, j.ends))) j]);
      for (final j in has) {
        if (had.contains(j)) continue;
        // What another change chose meanwhile for the same corner would count in its place.
        next = next
            ._with(joints: [for (final o in next.joints) if (has.any((a) => _sameEnds(a.ends, o.ends)) || !_sameCorner(o.ends, j.ends)) o])
            .withJoint(j);
      }
    }
    if (after.gap != before.gap) next = next.withGap(after.gap);
    return next._tidied();
  }

  /// Without anything of [sketch].
  FabricationState withoutSketch(FrameSketch sketch, {Iterable<String> memberIds = const []}) {
    final prefix = _lineKey(sketch.sketchId ?? sketch.featureId, '');
    return _with(
      sources: [
        for (final s in sources)
          if (s.sketchFeatureId != sketch.featureId && !(s.lineKey?.startsWith(prefix) ?? false)) s,
      ],
      members: {...members}..removeWhere((member, _) => memberIds.contains(member)),
    )._tidied();
  }
}

/// Which lines the sources of a state take: for asking about many lines.
class LinesTaken {
  LinesTaken(Iterable<FrameSource> sources) {
    for (final s in sources) {
      final key = s.lineKey;
      if (key != null) {
        _single.add(key);
      } else if (s.sketchFeatureId case final sketch?) {
        final except = {...s.except};
        _whole.update(sketch, (e) => e.intersection(except), ifAbsent: () => except);
      }
    }
  }

  final Set<String> _single = {};
  final Map<String, Set<String>> _whole = {};

  bool takes(FrameLine line) =>
      _single.contains(line.key) || (line.sketchFeatureId != null && (_whole[line.sketchFeatureId]?.contains(line.lineId) == false));
}

/// A member as the server built it.
class FrameMember extends _Json {
  const FrameMember(super.json);

  String get id => json['id'] as String;
  String get bodyId => json['body_id'] as String;
  String get sourceId => json['source_id'] as String;

  /// The members its lines would be one by one: more than [id] for a bent piece.
  List<String> get lineIds => [for (final id in (json['line_ids'] as List?) ?? [id]) id as String];
  String get section => json['section'] as String;
  double get lengthMm => _number(json['length_mm']);

  /// Null when neither the member, its section nor the part has a material.
  double? get massKg => (json['mass_kg'] as num?)?.toDouble();
  vm.Vector3 get start => _point(json['start']);
  vm.Vector3 get end => _point(json['end']);

}

vm.Vector3 _point(Object? v) {
  final [x, y, z] = [for (final n in v as List) (n as num).toDouble()];
  return vm.Vector3(x, y, z);
}

/// Where ends of members meet, as the server made it.
class FrameJoint extends _Json {
  const FrameJoint(super.json);

  List<String> get ends => [for (final e in json['ends'] as List) e as String];
  vm.Vector3 get at => _point(json['at']);
  String get kind => json['kind'] as String;
  List<String>? get order => (json['order'] as List?)?.cast<String>();
  double? get radius => (json['radius'] as num?)?.toDouble();
  double get gap => _number(json['gap']);

  /// By the user, rather than the usual way.
  bool get chosen => json['chosen'] as bool? ?? false;

  /// The members that meet here, each once.
  List<String> get memberIds => {for (final e in ends) memberOfEnd(e)}.toList();
}

/// One way to make a corner, with the pieces there as they would be.
class JointOption extends _Json {
  JointOption(super.json);

  /// Those a choice for it names; none when that is how it is made without a choice.
  List<String> get ends => [for (final e in (json['ends'] as List?) ?? const []) e as String];
  String get kind => json['kind'] as String;
  List<String>? get order => (json['order'] as List?)?.cast<String>();
  double? get radius => (json['radius'] as num?)?.toDouble();

  /// This is how the corner is made now.
  bool get inForce => json['chosen'] as bool? ?? false;
  List<FabricationWarning> get warnings =>
      [for (final w in (json['warnings'] as List?) ?? const []) FabricationWarning(w as Map<String, dynamic>)];
  late final List<({String memberId, MeshDto mesh})> bodies = [
    for (final b in (json['bodies'] as List?) ?? const [])
      (memberId: (b as Map)['member_id'] as String, mesh: MeshDto.fromJson(b['mesh'] as Map<String, dynamic>)),
  ];
}

/// What the server remarks about a fabrication it did build.
class FabricationWarning extends _Json {
  const FabricationWarning(super.json);

  String get code => json['code'] as String? ?? '';
  String get message => json['message'] as String? ?? code;
  List<String> get memberIds => [for (final id in (json['member_ids'] as List?) ?? const []) id as String];
  List<String> get ends => [for (final e in (json['ends'] as List?) ?? const []) e as String];
}

/// What the server answers to every call about a fabrication, and what a part's list of features has for one.
class FabricationAnswer extends _Json {
  const FabricationAnswer(super.json);

  String get id => json['id'] as String;
  FabricationState get state => FabricationState(json['state'] as Map<String, dynamic>);

  /// Some member stands as the server chose, which is not stored: the state is to be sent back once.
  bool get unsavedUp => json['unsaved_up'] as bool? ?? false;
  List<FrameMember> get members => [for (final m in (json['members'] as List?) ?? const []) FrameMember(m as Map<String, dynamic>)];
  List<FrameJoint> get joints => [for (final j in (json['joints'] as List?) ?? const []) FrameJoint(j as Map<String, dynamic>)];
  List<FabricationWarning> get warnings =>
      [for (final w in (json['warnings'] as List?) ?? const []) FabricationWarning(w as Map<String, dynamic>)];

  /// Sources whose line, edge or sketch is gone, with why (`reference_reasons`).
  Map<String, String> get lostSources {
    final sources = state.sources;
    final reasons = (json['reference_reasons'] as Map?) ?? const {};
    final lost = <String, String>{};
    for (final path in (json['lost_references'] as List?) ?? const []) {
      final at = int.tryParse(RegExp(r'sources\[(\d+)\]').firstMatch(path as String)?.group(1) ?? '');
      if (at != null && at < sources.length) lost[sources[at].id] = reasons[path] as String? ?? '';
    }
    return lost;
  }

  /// How many members go when the features [featureIds], with the bodies made by them, and the 2D sketches [sketchIds] are deleted.
  int membersLostWith(Set<String> featureIds, {Set<String> sketchIds = const {}}) {
    final sources = {for (final s in state.sources) s.id: s};
    bool goes(FrameSource? s) {
      if (s == null) return false;
      final line = s.line;
      if (line == null) return featureIds.contains(s.sketchFeatureId);
      return featureIds.contains(line.sketch3DFeatureId) ||
          sketchIds.contains(line.sketchId) ||
          (line.edgeRef != null && featureIds.contains(line.edgeRef!.bodyId.split('#').first));
    }

    return members.where((m) => goes(sources[m.sourceId])).length;
  }
}
