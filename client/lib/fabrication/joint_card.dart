import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../api/sketch_api_client.dart' show ApiException;
import '../viewport3d/latest_call.dart';
import '../viewport3d/view_cube.dart' show ViewCubeBasis;
import 'corner_picture.dart';
import 'fabrication_state.dart';
import 'fabrication_tool.dart';
import 'frame_card.dart';
import 'joint_words.dart';
import 'number_box.dart';
import 'section_drawing.dart' show mmText;

/// The ways to make the corner that [FabricationTool.focus] is on, as pictures of it, and what the one in use can be given. A tap on a picture
/// makes it so at once.
class JointCard extends StatefulWidget {
  const JointCard({super.key, required this.tool, required this.joint, required this.layout, required this.keys, this.view});

  final FabricationTool tool;
  final FrameJoint joint;
  final FrameLayout layout;
  final FrameCardKeys keys;

  /// Where the user looks from: the pictures follow when it rests.
  final ValueListenable<ViewCubeBasis?>? view;

  @override
  State<JointCard> createState() => _JointCardState();
}

class _JointCardState extends State<JointCard> {
  FabricationTool get tool => widget.tool;
  FrameJoint get joint => widget.joint;

  final LatestCall _call = LatestCall();
  List<JointOption>? _options;

  CornerExtent? _extent;

  /// The answer [_options] go with.
  FabricationAnswer? _optionsOf;
  String? _error;

  /// Every change is made to the joints like this one, too.
  bool _alsoOthers = false;

  final ScrollController _across = ScrollController();
  double _tileWidth = 112;

  ViewCubeBasis? _view;
  Timer? _rest;

  late var _like = widget.layout.like(joint);

  @override
  void initState() {
    super.initState();
    _view = widget.view?.value;
    widget.view?.addListener(_turned);
    widget.keys.take(this, previous: () => _step(-1), next: () => _step(1));
    unawaited(_load());
  }

  @override
  void didUpdateWidget(JointCard old) {
    super.didUpdateWidget(old);
    if (identical(old.layout.answer, widget.layout.answer)) return;
    _like = widget.layout.like(joint);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.view?.removeListener(_turned);
    widget.keys.release(this);
    _rest?.cancel();
    _across.dispose();
    super.dispose();
  }

  void _turned() {
    _rest?.cancel();
    _rest = Timer(const Duration(milliseconds: 150), () => setState(() => _view = widget.view!.value));
  }

  Future<void> _load() async {
    final answer = widget.layout.answer, partId = tool.partId;
    if (partId == null) return;
    try {
      await _call.run(() => tool.api.jointOptions(partId, answer.id, joint.ends), (options) {
        if (!mounted) return;
        setState(() {
          _options = options;
          _extent = CornerExtent.of(options);
          _optionsOf = answer;
          _error = null;
        });
      });
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  JointChoice? get _choice => tool.state.choiceFor(joint.ends);

  /// How the corner is made: as tapped last, also while the server is still at it.
  JointOption? get _now {
    final options = _options;
    if (options == null) return null;
    final built = options.where((o) => o.inForce).firstOrNull;
    final choice = _choice;
    if (choice == null || identical(_optionsOf, tool.answer) && tool.state == tool.answer?.state) return built;
    final ends = choice.ends.toSet();
    return options.where((o) => o.kind == choice.kind && choice.order == null && setEquals(o.ends.toSet(), ends)).firstOrNull ??
        options.where((o) => o.kind == choice.kind && (choice.order == null || o.order == null || listEquals(o.order, choice.order))).firstOrNull ??
        options.where((o) => o.kind == choice.kind).firstOrNull ??
        built;
  }

  void _apply(JointChoice choice, {Object? step}) =>
      tool.change(FrameLayout.apply(tool.state, joint, choice, _alsoOthers ? _like : const []), step: step);

  void _take(JointOption option) {
    if (option == _now) return;
    final was = _choice;
    _apply(JointChoice.of(
      ends: option.ends.isEmpty ? joint.ends : option.ends,
      kind: option.kind,
      order: option.order,
      radius: option.kind == 'bend' && was?.kind == 'bend' ? was!.radius : null,
      gap: was?.gap,
    ));
  }

  /// The arrow keys.
  void _step(int by) {
    final options = _options, now = _now;
    if (options == null || options.length < 2 || tool.closing) return;
    final at = now == null ? 0 : options.indexOf(now) + by;
    _take(options[at % options.length]);
    // The one the keys come to is to be seen.
    if (!_across.hasClients) return;
    final left = (at % options.length) * (_tileWidth + 8), seen = _across.position;
    final to = seen.pixels.clamp(math.max(0.0, left + _tileWidth - seen.viewportDimension), math.max(0.0, left)).clamp(0.0, seen.maxScrollExtent).toDouble();
    if (to != seen.pixels) unawaited(_across.animateTo(to, duration: const Duration(milliseconds: 150), curve: Curves.easeOut));
  }

  /// Who runs through first, as chosen last. What was chosen may name members that have gone since, and not know one that came.
  List<String>? get _orderNow {
    final built = _now?.order ?? joint.order, chosen = _choice?.order;
    if (chosen == null) return built;
    final here = joint.memberIds.toSet();
    return [...chosen.where(here.contains), ...?built?.where((id) => here.contains(id) && !chosen.contains(id))];
  }

  /// The member of the joint that [piece] is: a bent one can be named after a line that ends elsewhere.
  String _memberOf(String piece) {
    final lines = widget.layout.lineIdsOf(piece);
    return joint.memberIds.firstWhere((id) => id == piece, orElse: () => joint.memberIds.firstWhere(lines.contains, orElse: () => piece));
  }

  /// The joint as it is, as a choice: what a change of its order, radius or gap goes on from.
  JointChoice get _asChoice {
    final now = _now, was = _choice;
    if (was != null && (now == null || now.kind == was.kind)) return was;
    return JointChoice.of(
      ends: now == null || now.ends.isEmpty ? joint.ends : now.ends,
      kind: now?.kind ?? joint.kind,
      order: now?.order ?? joint.order,
    );
  }

  JointChoice _with(String key, Object? value) => JointChoice({..._asChoice.json, key: value});

  @override
  Widget build(BuildContext context) {
    final layout = widget.layout, members = joint.memberIds, now = _now, options = _options;
    final theme = Theme.of(context), small = theme.textTheme.bodySmall;
    final open = !tool.closing;
    final kind = now?.kind ?? joint.kind;
    final order = _orderNow;
    final notes = {
      for (final w in layout.answer.warnings)
        if (w.ends.any(joint.ends.contains)) w.message,
    };
    return FrameCard(
      key: const ValueKey('joint-card'),
      title: 'Joint of ${members.length} members',
      about: layout.kindWords(joint, kind, order, now?.ends ?? _choice?.ends ?? const []) + (joint.chosen || _choice != null ? '' : ', the usual way'),
      busy: tool.working || options == null && _error == null,
      onClose: () => tool.setFocus(null),
      tool: tool,
      children: [
        SizedBox(
          height: 124,
          child: _error != null && options == null
              ? Center(
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Flexible(child: Text(_error!, style: small?.copyWith(color: theme.colorScheme.error))),
                    TextButton(key: const ValueKey('joint-retry'), onPressed: () => unawaited(_load()), child: const Text('Try again')),
                  ]),
                )
              : LayoutBuilder(builder: (context, box) => ListView(
                  key: const ValueKey('joint-options'),
                  controller: _across,
                  scrollDirection: Axis.horizontal,
                  children: [
                    for (final (i, o) in (options ?? const <JointOption>[]).indexed)
                      _OptionTile(
                        key: ValueKey('joint-option-$i'),
                        // Three go side by side where they nearly do.
                        width: _tileWidth = options!.length == 3 ? ((box.maxWidth - 16) / 3).clamp(90, 112) : 112,
                        words: layout.kindWords(joint, o.kind, o.order, o.ends),
                        chosen: o == now,
                        warning: o.warnings.isNotEmpty,
                        tooltip: [for (final w in o.warnings) w.message].join('\n'),
                        onTap: open ? () => _take(o) : null,
                        picture: CornerPicture(option: o, extent: _extent, view: _view, colourOf: (piece) => cornerColour(members, _memberOf(piece))),
                      ),
                  ],
                )),
        ),
        for (final n in notes)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(children: [
              Icon(Icons.warning_amber_rounded, size: 18, color: theme.colorScheme.error),
              const SizedBox(width: 6),
              Expanded(child: Text(n, style: small)),
            ]),
          ),
        if (kind == 'through' && order != null && order.length > 2) ..._order(order, members, open),
        const SizedBox(height: 10),
        Wrap(spacing: 10, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
          if (kind == 'bend')
            NumberBox(
              key: const ValueKey('joint-radius'),
              label: 'Radius',
              value: _choice?.radius,
              empty: joint.radius == null ? 'Usual' : mmText(double.parse(joint.radius!.toStringAsFixed(1))),
              above: 0,
              onChanged: open ? (v) => _apply(_with('radius', v), step: 'radius') : null,
            ),
          if (kind != 'open' && kind != 'bend')
            NumberBox(
              key: const ValueKey('joint-gap'),
              label: 'Gap',
              value: _choice?.gap,
              empty: mmText(tool.state.gap),
              least: 0,
              onChanged: open && (_choice != null || now != null) ? (v) => _apply(_with('gap', v), step: 'gap') : null,
            ),
          if (_choice != null)
            TextButton(
              key: const ValueKey('joint-usual'),
              onPressed: open ? _usual : null,
              child: const Text('The usual way'),
            ),
        ]),
        if (_like.isNotEmpty)
          CheckboxListTile(
            key: const ValueKey('joint-same'),
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _alsoOthers,
            title: Text(_like.length == 1 ? 'Same for the other one like this' : 'Same for the ${_like.length} others like this'),
            onChanged: open && now != null
                ? (on) {
                    setState(() => _alsoOthers = on!);
                    if (on!) _apply(_asChoice);
                  }
                : null,
          ),
      ],
    );
  }

  void _usual() {
    var next = tool.state.withoutJoint(joint.ends);
    if (_alsoOthers) {
      for (final other in _like) {
        next = next.withoutJoint(other.joint.ends);
      }
    }
    tool.change(next);
  }

  List<Widget> _order(List<String> order, List<String> members, bool open) => [
        const SizedBox(height: 6),
        Text('Who runs through first: drag to change', style: Theme.of(context).textTheme.bodySmall),
        ReorderableListView(
          key: const ValueKey('joint-order'),
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          buildDefaultDragHandles: false,
          onReorderItem: (from, to) {
            final next = [...order];
            next.insert(to, next.removeAt(from));
            // An end that came after the choice is to count in it, too.
            final ends = {..._asChoice.ends, for (final e in joint.ends) if (next.contains(memberOfEnd(e))) e};
            _apply(JointChoice({..._asChoice.json, 'ends': [...ends], 'order': next}));
          },
          children: [
            for (final (i, id) in order.indexed)
              ReorderableDragStartListener(
                key: ValueKey('joint-order-$id'),
                index: i,
                enabled: open,
                child: SizedBox(
                  height: 40,
                  child: Row(children: [
                    SizedBox(width: 24, child: Text('${i + 1}', style: const TextStyle(fontWeight: FontWeight.bold))),
                    Container(
                      width: 14,
                      height: 14,
                      margin: const EdgeInsets.only(right: 8),
                      decoration: BoxDecoration(color: cornerColour(members, id), borderRadius: BorderRadius.circular(3)),
                    ),
                    Expanded(child: Text(widget.layout.memberWords(id), overflow: TextOverflow.ellipsis)),
                    const Icon(Icons.drag_handle),
                  ]),
                ),
              ),
          ],
        ),
      ];
}

class _OptionTile extends StatelessWidget {
  const _OptionTile({super.key, required this.width, required this.words, required this.chosen, required this.warning, required this.tooltip, required this.onTap, required this.picture});

  final double width;
  final String words;
  final bool chosen;
  final bool warning;
  final String tooltip;
  final VoidCallback? onTap;
  final Widget picture;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Semantics(
        selected: chosen,
        button: true,
        child: Tooltip(
          message: tooltip.isEmpty ? words : tooltip,
          child: Material(
            color: chosen ? scheme.primaryContainer : scheme.surfaceContainerHigh,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(color: chosen ? scheme.primary : scheme.outlineVariant, width: chosen ? 2.5 : 1),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: SizedBox(
                width: width,
                child: Column(children: [
                  Expanded(
                    child: Stack(children: [
                      Positioned.fill(child: Padding(padding: const EdgeInsets.all(4), child: picture)),
                      if (chosen) Positioned(right: 4, top: 4, child: Icon(Icons.check_circle, size: 18, color: scheme.primary)),
                      if (warning) Positioned(left: 4, top: 4, child: Icon(Icons.warning_amber_rounded, size: 18, color: scheme.error)),
                    ]),
                  ),
                  SizedBox(
                    height: 34,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Text(words, maxLines: 2, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: Theme.of(context).textTheme.labelMedium?.copyWith(height: 1.1)),
                      ),
                    ),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
