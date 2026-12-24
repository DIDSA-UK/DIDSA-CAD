/// The parts on the plate shown, as a list; what can be done with one besides moving it; and the tabs of the plates.
library;

import 'package:material_ui/material_ui.dart';

import '../layout/adaptive_sheet.dart';
import 'design_link.dart';
import 'slicer_controller.dart';
import 'slicer_format.dart';
import 'slicer_part.dart';
import 'slicer_widgets.dart';

TextStyle _small(BuildContext context) => TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant);

/// On a PC always there, on the left; on a phone in a sheet ([showParts]).
class PartsList extends StatelessWidget {
  const PartsList({super.key, required this.slicer, required this.onArrange, this.onChosen});

  final SlicerController slicer;
  final VoidCallback onArrange;

  /// Called when a part, a plate or Arrange was tapped.
  final VoidCallback? onChosen;

  @override
  Widget build(BuildContext context) {
    final parts = slicer.parts, theme = Theme.of(context);
    return CustomScrollView(
      key: const ValueKey('parts-list'),
      shrinkWrap: onChosen != null,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
          sliver: SliverToBoxAdapter(
            child: Text(
              '${slicer.plates.length > 1 ? 'Plate ${slicer.numberOf(slicer.plate)}' : 'On this plate'}${parts.length > 1 ? ': ${parts.length} parts' : ''}',
              style: theme.textTheme.titleSmall,
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          sliver: parts.isEmpty
              ? SliverToBoxAdapter(child: Text('Nothing yet', style: TextStyle(color: theme.colorScheme.onSurfaceVariant)))
              : SliverList.builder(itemCount: parts.length, itemBuilder: (context, i) => _line(context, parts[i])),
        ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          sliver: SliverToBoxAdapter(
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                if (onChosen != null && slicer.offersArrange && slicer.partsInAll > 1)
                  OutlinedButton(key: const ValueKey('list-arrange'), onPressed: slicer.canArrange ? () => _then(onArrange) : null, child: const Text('Arrange')),
                if (slicer.hasParts)
                  TextButton.icon(
                    key: const ValueKey('add-plate'),
                    onPressed: parts.isNotEmpty && slicer.canChangePlate ? () => _then(slicer.addPlate) : null,
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('Add a plate'),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  void _then(VoidCallback action) {
    onChosen?.call();
    action();
  }

  Widget _line(BuildContext context, PlatePart part) {
    final scheme = Theme.of(context).colorScheme, at = part.placement;
    final news = slicer.newsOf(part);
    final about = [
      formatSize(part.model.size * at.scale),
      if (at.scale != 1) '${formatNumber(at.scale * 100, decimals: 1)}%',
      if (at.mirrored) 'mirrored',
      if (part.problem case final problem?) problem.label,
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: SlicerCard(
        key: ValueKey('part-${part.id}'),
        padding: const EdgeInsets.only(left: 10, top: 5, bottom: 5),
        border: part.problem != null ? scheme.error : (part == slicer.selected ? scheme.primary : null),
        onTap: () => _then(() => slicer.select(part)),
        child: Row(
          children: [
            if (part.kept) const Padding(padding: EdgeInsets.only(right: 6), child: Icon(Icons.push_pin, size: 16, semanticLabel: 'Kept here')),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(part.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                  Text(about.join(' · '), style: _small(context).copyWith(color: part.problem == null ? null : scheme.error)),
                  if (news != DesignNews.none)
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      children: [
                        Text(
                          news == DesignNews.newer ? 'Newer version' : 'No longer in the design',
                          key: ValueKey('part-news-${part.id}'),
                          style: _small(context).copyWith(color: scheme.primary, fontWeight: FontWeight.w600),
                        ),
                        if (news == DesignNews.newer)
                          TextButton(key: ValueKey('part-update-${part.id}'), onPressed: slicer.canEdit ? () => slicer.updateFromDesign(part) : null, child: const Text('Update')),
                      ],
                    ),
                ],
              ),
            ),
            PartMenu(slicer: slicer, part: part),
          ],
        ),
      ),
    );
  }
}

/// The phone's parts list. It closes when something in it was chosen.
Future<void> showParts(BuildContext context, SlicerController slicer, {required VoidCallback onArrange}) => showAdaptiveSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.7),
          child: ListenableBuilder(
            listenable: slicer,
            builder: (context, _) => PartsList(slicer: slicer, onArrange: onArrange, onChosen: () => Navigator.of(context).pop()),
          ),
        ),
      ),
    );

/// Rename, update, keep here, make separate, to another plate, remove.
class PartMenu extends StatelessWidget {
  const PartMenu({super.key, required this.slicer, required this.part});

  final SlicerController slicer;
  final PlatePart part;

  @override
  Widget build(BuildContext context) {
    PopupMenuItem<VoidCallback> line(String key, String label, IconData icon, VoidCallback action) => PopupMenuItem(
          key: ValueKey(key),
          value: action,
          child: Row(children: [Icon(icon, size: 20), const SizedBox(width: 12), Flexible(child: Text(label))]),
        );
    return PopupMenuButton<VoidCallback>(
      key: ValueKey('part-menu-${part.id}'),
      tooltip: 'More for ${part.name}',
      enabled: slicer.canEdit,
      onSelected: (action) => action(),
      itemBuilder: (_) => [
        line('part-rename', 'Rename', Icons.edit_outlined, () => _rename(context)),
        if (slicer.newsOf(part) == DesignNews.newer) line('part-update', 'Update from the design', Icons.sync, () => slicer.updateFromDesign(part)),
        if (slicer.offersArrange)
          part.kept
              ? line('part-keep', 'Let Arrange move it', Icons.push_pin, () => slicer.keepHere(part, false))
              : line('part-keep', 'Keep here', Icons.push_pin_outlined, () => slicer.keepHere(part, true)),
        if (slicer.linkedTo(part).isNotEmpty) line('part-separate', 'Make separate', Icons.link_off, () => slicer.makeSeparate(part)),
        for (final plate in slicer.plates)
          if (plate != slicer.plate)
            line('part-to-${slicer.numberOf(plate)}', 'Move to plate ${slicer.numberOf(plate)}', Icons.arrow_forward, () => slicer.moveToPlate(part, plate)),
        if (slicer.parts.length > 1) line('part-to-new', 'Move to a new plate', Icons.add, () => slicer.moveToPlate(part, null)),
        line('part-remove', 'Remove', Icons.delete_outline, () => slicer.remove(part)),
      ],
    );
  }

  Future<void> _rename(BuildContext context) async {
    final name = await askName(context, part.name);
    if (name != null) slicer.rename(part, name);
  }
}

/// Null when the user changed their mind.
Future<String?> askName(BuildContext context, String name) => showDialog<String>(context: context, builder: (_) => _NameDialog(name: name));

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.name});

  final String name;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _text = TextEditingController(text: widget.name)..selection = TextSelection(baseOffset: 0, extentOffset: widget.name.length);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _done() => Navigator.of(context).pop(_text.text);

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Rename'),
        scrollable: true,
        content: TextField(key: const ValueKey('part-name'), controller: _text, autofocus: true, maxLength: 80, onSubmitted: (_) => _done()),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
          FilledButton(key: const ValueKey('part-name-ok'), onPressed: _done, child: const Text('OK')),
        ],
      );
}

/// One for each plate, over the top of the picture, with how its own print file stands.
class PlateTabs extends StatelessWidget {
  const PlateTabs({super.key, required this.slicer});

  final SlicerController slicer;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.centerLeft,
        child: SingleChildScrollView(
          key: const ValueKey('plate-tabs'),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
          child: Row(
            children: [
              for (final (i, plate) in slicer.plates.indexed) Padding(padding: const EdgeInsets.only(right: 6), child: _tab(context, plate, i + 1)),
            ],
          ),
        ),
      );

  Widget _tab(BuildContext context, Plate plate, int number) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, word) = switch (plate) {
      _ when slicer.slicingPlate == plate => (null, 'slicing'),
      _ when slicer.misplacedOn(plate).isNotEmpty || plate.parts.length > kMostOnPlate || plate.problem != null => (Icon(Icons.warning_amber, size: 18, color: scheme.error), 'has a problem'),
      _ when plate.result == null => (const Icon(Icons.layers_outlined, size: 18), 'not sliced'),
      _ when slicer.outOfDateOn(plate) => (const Icon(Icons.update, size: 18), 'out of date'),
      _ => (Icon(Icons.check, size: 18, color: scheme.primary), 'ready to save'),
    };
    return Semantics(
      label: 'Plate $number, $word',
      child: ChoiceChip(
        key: ValueKey('plate-$number'),
        showCheckmark: false,
        avatar: icon ?? const Padding(padding: EdgeInsets.all(2), child: CircularProgressIndicator(strokeWidth: 2)),
        tooltip: word[0].toUpperCase() + word.substring(1),
        label: ExcludeSemantics(child: Text('Plate $number')),
        selected: plate == slicer.plate,
        onSelected: slicer.canChangePlate ? (_) => slicer.showPlate(plate) : null,
      ),
    );
  }
}
