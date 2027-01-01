import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../api/fabrication_api.dart';
import '../api/sketch_api_client.dart' show ApiException;
import 'fabrication_state.dart';
import 'fabrication_tool.dart';
import 'frame_card.dart';
import 'joint_words.dart';
import 'number_box.dart';
import 'section_catalogue.dart';
import 'section_places.dart';

/// Changes to the members that [FabricationTool.focus] is on. A bent piece is one: what is chosen for it is chosen for all its lines.
class MemberCard extends StatefulWidget {
  const MemberCard({
    super.key,
    required this.tool,
    required this.ids,
    required this.layout,
    required this.keys,
    required this.onSection,
    required this.onTakeOut,
  });

  final FabricationTool tool;

  /// The lines, the first one tapped first.
  final Set<String> ids;
  final FrameLayout layout;
  final FrameCardKeys keys;

  /// Asks for another section, beginning with this one.
  final Future<SectionChoice?> Function(SectionChoice? current) onSection;
  final void Function(Set<String> ids) onTakeOut;

  @override
  State<MemberCard> createState() => _MemberCardState();
}

class _MemberCardState extends State<MemberCard> {
  FabricationTool get tool => widget.tool;
  FrameLayout get layout => widget.layout;

  SectionCatalogue? _catalogue;

  // The drawing of the first member's section.
  SteelSection? _drawn;
  SectionOutline? _outline;
  List<SectionPlace> _places = const [];
  bool _placesHaveCorners = false;

  @override
  void initState() {
    super.initState();
    widget.keys.take(this, previous: () => _size(-1), next: () => _size(1));
    unawaited(_loadCatalogue());
    _draw();
  }

  @override
  void didUpdateWidget(MemberCard old) {
    super.didUpdateWidget(old);
    _draw();
  }

  @override
  void dispose() {
    widget.keys.release(this);
    super.dispose();
  }

  Future<void> _loadCatalogue() async {
    try {
      final catalogue = await tool.api.sections();
      if (mounted) setState(() => _catalogue = catalogue);
    } on ApiException {
      // Without it there is no next size; the sheet for another section says why.
    }
  }

  void _draw() {
    final section = _sectionOf(widget.ids.first)?.section;
    if (section == null || section == _drawn) return;
    _drawn = section;
    unawaited(() async {
      try {
        final outline = await tool.api.outline(section.shape, section.dims, own: section.outline);
        if (mounted && _drawn == section) setState(() => _setOutline(outline));
      } on ApiException {
        if (mounted && _drawn == section) setState(() => _drawn = _outline = null); // Asked for again with the next change.
      }
    }());
  }

  void _setOutline(SectionOutline outline) {
    _outline = outline;
    _placesHaveCorners = _oneSection;
    _places = sectionPlaces(outline, corners: _placesHaveCorners);
  }

  // --- What the members are ---

  /// Each piece once, by the line of it that was tapped first.
  List<String> get _pieces {
    final seen = <String>{}, firsts = <String>[];
    for (final id in widget.ids) {
      if (seen.contains(id)) continue;
      seen.addAll(layout.lineIdsOf(id));
      firsts.add(id);
    }
    return firsts;
  }

  /// Null for the other lines of a bent piece: that has the source of the line it is named after.
  String? _sourceOf(String id) => layout.piecesOf(id).where((m) => m.id == id).firstOrNull?.sourceId;

  SectionChoice? _sectionOf(String id) {
    final state = tool.state, own = state.choiceOf(id).section;
    final source = _sourceOf(id);
    final key = own ?? state.sources.where((s) => s.id == source).firstOrNull?.section ?? layout.piecesOf(id).firstOrNull?.section;
    return key == null ? null : state.sectionByKey(key)?.choice;
  }

  bool get _oneSection {
    final first = _sectionOf(widget.ids.first)?.section;
    return widget.ids.every((id) => _sectionOf(id)?.section == first);
  }

  // --- Changing them ---

  /// [change] is given each line, whether it runs against the first of its piece, and what is chosen for that first one.
  void _change(MemberChoice Function(MemberChoice was, bool against, MemberChoice first) change, {Object? step}) {
    var next = tool.state;
    for (final first in _pieces) {
      final along = layout.alongPiece(first), chosen = next.choiceOf(first);
      next = next.withMembers(along.keys, (id, was) => change(was, along[id]!, chosen));
    }
    tool.change(next, step: step);
  }

  void _turnBy(double degrees) => _change((was, against, _) => was.withTurn(was.turn + (against ? -degrees : degrees)));

  void _turnTo(double degrees) => _change((was, against, first) {
        final by = degrees - first.turn;
        return was.withTurn(was.turn + (against ? -by : by));
      }, step: 'turn');

  void _mirror(bool on) => _change((was, _, first) => first.mirror == on ? was : was.withMirror(!was.mirror));

  void _place(Object anchor, vm.Vector2 shift) => _placeEach((_) => (anchor, shift));

  /// Each member keeps its own anchor, and its shift the other way.
  void _shiftAcross(double mm) => _placeEach((first) => (first.anchor, vm.Vector2(mm, first.shift.y)), step: 'shift-x');
  void _shiftUp(double mm) => _placeEach((first) => (first.anchor, vm.Vector2(first.shift.x, mm)), step: 'shift-y');

  /// [place] is given what is chosen for the first line of a piece.
  void _placeEach((Object, vm.Vector2) Function(MemberChoice first) place, {Object? step}) => _change((was, against, first) {
        final (anchor, shift) = place(first);
        // Seen along the piece, left and right of a line that runs the other way have changed over, unless its section is mirrored for that.
        final over = against && was.mirror == first.mirror;
        if (!over) return was.withPlace(anchor, shift);
        final other = switch (anchor) { final int n => n + const [2, 0, -2][(n - 1) % 3], _ => anchor };
        return was.withPlace(other, vm.Vector2(shift.x == 0 ? 0 : -shift.x, shift.y));
      }, step: step);

  /// The size after ([by] 1) or before (-1) that of [id] in its family; null when there is none.
  SectionChoice? _nextSize(String id, int by) {
    final now = _sectionOf(id), catalogue = _catalogue;
    if (now == null || catalogue == null) return null;
    final family = catalogue.family(now.section.family), size = catalogue.sizeOf(now.section);
    if (family == null || size == null) return null;
    final at = family.sizes.indexOf(size) + by;
    return at < 0 || at >= family.sizes.length ? null : SectionChoice(family.sectionOf(family.sizes[at]), now.material);
  }

  Map<String, SectionChoice> _nextSizes(int by) => {
        for (final first in _pieces)
          if (_nextSize(first, by) case final next?)
            for (final id in layout.lineIdsOf(first)) id: next,
      };

  void _size(int by) {
    if (tool.closing) return;
    final next = _nextSizes(by);
    if (next.isNotEmpty) tool.change(tool.state.withMemberSections(next, _sourceOf));
  }

  Future<void> _otherSection() async {
    final picked = await widget.onSection(_sectionOf(widget.ids.first));
    if (picked == null || !mounted) return;
    tool.change(tool.state.withMemberSections({
      for (final first in _pieces)
        for (final id in layout.lineIdsOf(first)) id: picked,
    }, _sourceOf));
  }

  // --- The card ---

  @override
  Widget build(BuildContext context) {
    final pieces = _pieces, first = widget.ids.first, choice = tool.state.choiceOf(first);
    final section = _sectionOf(first), one = _oneSection, open = !tool.closing;
    if (_outline != null && one != _placesHaveCorners) _setOutline(_outline!);
    final outline = _outline;
    final built = [for (final p in pieces) ...layout.piecesOf(p)];
    final masses = built.map((m) => m.massKg).nonNulls.toList();
    final mass = masses.length < built.length ? null : masses.fold(0.0, (sum, m) => sum + m);
    final line = layout.segmentOf(first);
    final canMirror = {for (final p in pieces) _sectionOf(p)?.section.shape}.any(const {'angle', 'channel', 'own'}.contains);
    final less = _nextSizes(-1).isNotEmpty, more = _nextSizes(1).isNotEmpty;
    return FrameCard(
      key: const ValueKey('member-card'),
      title: pieces.length == 1 ? 'Member' : '${pieces.length} members',
      about: [
        if (pieces.length == 1) ...[
          if (built.isNotEmpty) '${built.map((m) => m.lengthMm.toStringAsFixed(0)).join(' + ')} mm',
          if (line != null && layout.lineIdsOf(first).length == 1) wayWords(line.$2 - line.$1).toLowerCase(),
          if (layout.lineIdsOf(first).length > 1) 'one bent piece',
        ],
        if (mass != null) '${mass.toStringAsFixed(1)} kg',
      ].join('  ·  '),
      busy: tool.working,
      onClose: () => tool.setFocus(null),
      tool: tool,
      children: [
        Row(children: [
          IconButton.filledTonal(
            key: const ValueKey('member-size-down'),
            tooltip: 'The next size down',
            icon: const Icon(Icons.chevron_left),
            onPressed: open && less ? () => _size(-1) : null,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: OutlinedButton(
              key: const ValueKey('member-section'),
              onPressed: open ? () => unawaited(_otherSection()) : null,
              child: Text(one ? section?.section.name ?? 'Section' : 'Several sections', overflow: TextOverflow.ellipsis),
            ),
          ),
          const SizedBox(width: 6),
          IconButton.filledTonal(
            key: const ValueKey('member-size-up'),
            tooltip: 'The next size up',
            icon: const Icon(Icons.chevron_right),
            onPressed: open && more ? () => _size(1) : null,
          ),
        ]),
        const SizedBox(height: 8),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text('Tap a point to put the line there', style: Theme.of(context).textTheme.bodySmall),
              if (outline == null)
                const SizedBox(height: 150)
              else
                SectionPlaceDrawing(
                  key: const ValueKey('member-place'),
                  outline: outline,
                  choice: choice,
                  places: _places,
                  onPlace: open ? (p) => _place(p.anchor, p.shift) : null,
                ),
              // The origin of the sketch can lie too far from the section to be a dot in its drawing.
              if (outline != null && _places.any((p) => p.anchor == 'origin' && !nearSection(outline, p.at)))
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    key: const ValueKey('member-origin'),
                    onPressed: open ? () => _place('origin', vm.Vector2.zero()) : null,
                    child: const Text("Put it on the sketch's origin"),
                  ),
                ),
            ]),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 116,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                IconButton.filledTonal(
                  key: const ValueKey('member-turn-left'),
                  tooltip: 'Turn by 90° to the left',
                  icon: const Icon(Icons.rotate_90_degrees_ccw),
                  onPressed: open ? () => _turnBy(90) : null,
                ),
                IconButton.filledTonal(
                  key: const ValueKey('member-turn-right'),
                  tooltip: 'Turn by 90° to the right',
                  icon: const Icon(Icons.rotate_90_degrees_cw_outlined),
                  onPressed: open ? () => _turnBy(-90) : null,
                ),
              ]),
              const SizedBox(height: 12),
              NumberBox(key: const ValueKey('member-turn'), label: 'Turn', unit: '°', value: choice.turn, width: 116, onChanged: open ? (v) => _turnTo(v!) : null),
              const SizedBox(height: 6),
              if (canMirror)
                FilterChip(key: const ValueKey('member-mirror'), label: const Text('Mirrored'), selected: choice.mirror, onSelected: open ? _mirror : null),
              ActionChip(
                key: const ValueKey('member-centroid'),
                label: const Text('Centroid'),
                tooltip: 'The line runs through the centroid of the section',
                onPressed: open && choice.anchor != 'centroid' ? () => _place('centroid', vm.Vector2.zero()) : null,
              ),
            ]),
          ),
        ]),
        const SizedBox(height: 12),
        Wrap(spacing: 10, runSpacing: 10, children: [
          NumberBox(
            key: const ValueKey('member-shift-x'),
            label: 'Shift across',
            value: choice.shift.x,
            width: 130,
            onChanged: open ? (v) => _shiftAcross(v!) : null,
          ),
          NumberBox(
            key: const ValueKey('member-shift-y'),
            label: 'Shift up',
            value: choice.shift.y,
            width: 130,
            onChanged: open ? (v) => _shiftUp(v!) : null,
          ),
        ]),
        const SizedBox(height: 6),
        Row(children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [
                if (pieces.length == 1)
                  for (final j in layout.answer.joints)
                    if (_endsAt(j, first) case final where?)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ActionChip(
                          key: ValueKey('member-joint-${j.ends.join(',')}'),
                          avatar: const Icon(Icons.join_inner, size: 18),
                          label: Text(where),
                          tooltip: layout.kindWords(j, j.kind, j.order),
                          onPressed: open ? () => tool.setFocus(JointFocus(j.ends)) : null,
                        ),
                      ),
              ]),
            ),
          ),
          TextButton.icon(
            key: const ValueKey('member-take-out'),
            icon: const Icon(Icons.delete_outline, size: 18),
            label: const Text('Take out'),
            onPressed: open ? () => widget.onTakeOut({for (final p in pieces) ...layout.lineIdsOf(p)}) : null,
          ),
        ]),
      ],
    );
  }

  String? _endsAt(FrameJoint joint, String first) {
    final lines = layout.lineIdsOf(first);
    final mine = [for (final e in joint.ends) if (lines.contains(memberOfEnd(e))) e];
    if (mine.isEmpty) return null;
    if (lines.length > 1) return 'Joint';
    return switch (mine.first.split(':').last) { 'a' => 'Start joint', 'b' => 'End joint', _ => 'Joint on the way' };
  }
}
