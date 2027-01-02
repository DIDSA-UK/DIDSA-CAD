import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../viewport3d/keyboard_shortcuts.dart';
import '../viewport3d/resizable_tool_panel.dart' show BottomToolPanelFrame;
import 'fabrication_state.dart';
import 'fabrication_tool.dart';
import 'number_box.dart';
import 'section_drawing.dart' show mmText;

/// The Fabrication tool's panel. The lines are tapped in the view by the caller.
class FabricationPanel extends StatelessWidget {
  const FabricationPanel({
    super.key,
    required this.tool,
    required this.onSection,
    required this.onWholeSketch,
    this.wholeSketchTaken = false,
    required this.onDone,
    required this.onCancel,
    this.card,
    this.onPlace,
    this.onCutList,
  });

  final FabricationTool tool;
  final VoidCallback onSection;

  /// Null when no sketch in view has a line for it.
  final VoidCallback? onWholeSketch;

  /// The one sketch there is is taken whole: the button takes it out again.
  final bool wholeSketchTaken;
  final VoidCallback onDone;
  final VoidCallback onCancel;

  /// Shown in its place while [FabricationTool.focus] is on something: null when that is not to be seen yet.
  final Widget? Function(FrameFocus focus)? card;

  /// Opens the card of all the members: where the line runs through the section, and how that is turned.
  final VoidCallback? onPlace;

  /// Null when the server has no cut list.
  final VoidCallback? onCutList;

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: tool, builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    if (tool.focus case final focus?) {
      if (card?.call(focus) case final card?) return card;
    }
    final theme = Theme.of(context);
    final answer = tool.answer;
    final members = answer?.members ?? const <FrameMember>[];
    final masses = members.map((m) => m.massKg).nonNulls.toList();
    final mass = masses.length < members.length ? 'mass not known' : '${masses.fold(0.0, (sum, m) => sum + m).toStringAsFixed(1)} kg';
    final notes = [for (final w in answer?.warnings ?? const <FabricationWarning>[]) if (w.code != 'line_lost') w.message];
    final open = !tool.closing;
    final small = theme.textTheme.bodySmall;
    return BottomToolPanelFrame(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
        child: Column(
          key: const ValueKey('fabrication-panel'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 36,
              child: Row(children: [
                const Text('Fabrication', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    members.isEmpty
                        ? 'Tap lines to make members'
                        : '${members.length} ${members.length == 1 ? 'member' : 'members'}  ·  $mass',
                    key: const ValueKey('fabrication-count'),
                    style: small,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                // Up here the panel keeps its height, and the section its room, while loose ends come and go.
                if (notes.isNotEmpty) _notes(context, notes),
                SizedBox.square(
                  dimension: 16,
                  child: tool.working ? const CircularProgressIndicator(key: ValueKey('fabrication-working'), strokeWidth: 2) : null,
                ),
              ]),
            ),
            Row(children: [
              Expanded(
                child: Row(children: [
                  Flexible(
                    child: ActionChip(
                      key: const ValueKey('fabrication-section'),
                      avatar: const Icon(Icons.edit_outlined, size: 18),
                      label: Text(tool.section?.section.name ?? 'Section', overflow: TextOverflow.ellipsis),
                      tooltip: 'The section of the lines tapped next',
                      onPressed: open ? onSection : null,
                    ),
                  ),
                  const SizedBox(width: 6),
                  ActionChip(
                    key: const ValueKey('fabrication-gap'),
                    label: Text('Gap ${mmText(tool.state.gap)}'),
                    tooltip: 'Left open for the weld at every joint without a gap of its own',
                    onPressed: open ? () => unawaited(_askGap(context)) : null,
                  ),
                ]),
              ),
              if (onCutList != null)
                IconButton(
                  key: const ValueKey('fabrication-cut-list'),
                  tooltip: 'Cut list',
                  icon: const Icon(Icons.receipt_long_outlined),
                  onPressed: open && members.isNotEmpty ? onCutList : null,
                ),
              IconButton(
                key: const ValueKey('fabrication-undo'),
                tooltip: 'Undo',
                icon: const Icon(Icons.undo),
                onPressed: tool.canUndo ? tool.undo : null,
              ),
              IconButton(
                key: const ValueKey('fabrication-redo'),
                tooltip: 'Redo',
                icon: const Icon(Icons.redo),
                onPressed: tool.canRedo ? tool.redo : null,
              ),
            ]),
            // Always here, so that the panel keeps its height.
            OutlinedButton.icon(
              key: const ValueKey('fabrication-place'),
              icon: const Icon(Icons.rotate_90_degrees_ccw, size: 18),
              label: Text(members.length > 1 ? 'Place and turn all ${members.length}' : 'Place and turn', overflow: TextOverflow.ellipsis),
              onPressed: open && members.isNotEmpty ? onPlace : null,
            ),
            if (tool.hint ?? (tool.pickingSketch ? 'Tap a line of the sketch to take all its lines' : null) case final hint?)
              Text(hint, key: const ValueKey('fabrication-hint'), style: small),
            if (tool.error != null)
              Row(children: [
                Expanded(
                  child: Text(tool.error!,
                      key: const ValueKey('fabrication-error'), style: small?.copyWith(color: theme.colorScheme.error)),
                ),
                if (tool.canRetry)
                  TextButton(key: const ValueKey('fabrication-retry'), onPressed: open ? tool.retry : null, child: const Text('Try again')),
              ]),
            if (answer != null) ..._lost(context, answer, open),
            const SizedBox(height: 4),
            Row(
              children: [
                TextButton(
                  key: const ValueKey('fabrication-whole-sketch'),
                  onPressed: open ? onWholeSketch : null,
                  child: Text(tool.pickingSketch
                      ? 'One line'
                      : wholeSketchTaken
                          ? 'Take sketch out'
                          : 'Whole sketch'),
                ),
                const Spacer(),
                ToolPanelKeys(onConfirm: open ? onDone : null, onCancel: open ? onCancel : null),
                TextButton(key: const ValueKey('fabrication-cancel'), onPressed: open ? onCancel : null, child: const Text('Cancel')),
                const SizedBox(width: 8),
                FilledButton(key: const ValueKey('fabrication-done'), onPressed: open ? onDone : null, child: const Text('Done')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _askGap(BuildContext context) async {
    var gap = tool.state.gap;
    final done = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Gap at the joints'),
        content: StatefulBuilder(
          builder: (context, setState) => NumberBox(
            key: const ValueKey('fabrication-gap-box'),
            label: 'Gap',
            value: gap,
            empty: '0',
            least: 0,
            onChanged: (v) => setState(() => gap = v ?? 0),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
          FilledButton(key: const ValueKey('fabrication-gap-ok'), onPressed: () => Navigator.of(context).pop(true), child: const Text('OK')),
        ],
      ),
    );
    if (done ?? false) tool.change(tool.state.withGap(gap));
  }

  /// The lines that are gone, each with a way to take it out.
  List<Widget> _lost(BuildContext context, FabricationAnswer answer, bool open) {
    final theme = Theme.of(context);
    final small = theme.textTheme.bodySmall;
    final here = {for (final s in tool.state.sources) s.id};
    final lost = {for (final e in answer.lostSources.entries) if (here.contains(e.key)) e.key: e.value};
    return [
      if (lost.isNotEmpty)
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 112),
          child: ListView(
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            children: [
              for (final e in lost.entries)
                Row(children: [
                  Icon(Icons.link_off, size: 18, color: theme.colorScheme.error),
                  const SizedBox(width: 8),
                  Expanded(child: Text(lostText(e.value), style: small)),
                  TextButton(
                    key: ValueKey('fabrication-take-out-${e.key}'),
                    onPressed: open ? () => tool.change(tool.state.withoutSource(e.key)) : null,
                    child: const Text('Take out'),
                  ),
                ]),
            ],
          ),
        ),
    ];
  }

  Widget _notes(BuildContext context, List<String> notes) => TextButton.icon(
        key: const ValueKey('fabrication-notes'),
        style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8), tapTargetSize: MaterialTapTargetSize.shrinkWrap),
        icon: const Icon(Icons.info_outline, size: 18),
        label: Text(notes.length == 1 ? '1 note' : '${notes.length} notes'),
        onPressed: () => showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Notes'),
            content: SingleChildScrollView(child: Text(grouped(notes).join('\n\n'))),
            actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close'))],
          ),
        ),
      );

  /// Equal ones once, with how many there are.
  static List<String> grouped(List<String> notes) {
    final count = <String, int>{};
    for (final n in notes) {
      count.update(n, (c) => c + 1, ifAbsent: () => 1);
    }
    return [for (final e in count.entries) e.value == 1 ? e.key : '${e.value} ×: ${e.key}'];
  }

  static String lostText(String reason) => switch (reason) {
        'sketch_missing' => 'The sketch of a line is gone',
        'sketch_has_no_place' => 'The plane of its sketch is gone',
        'construction' => 'A line is a construction line now',
        'edge_lost' => 'The edge of a member is gone',
        'not_straight' => 'The edge of a member is no longer straight',
        'no_length' => 'A line has no length any more',
        _ => 'The line of a member is gone',
      };
}
