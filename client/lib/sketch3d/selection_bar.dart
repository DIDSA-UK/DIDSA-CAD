import 'package:material_ui/material_ui.dart';

import '../viewport3d/svg_icon.dart';
import 'bends.dart';
import 'drawing.dart' show DrawTool;
import 'geometry.dart' show plainNumber;
import 'sketch_3d_session.dart';
import 'things.dart';

/// The bar that comes up when something is selected in a 3D sketch: the sizes and relations it has, and those it can be given.
class Sketch3DSelectionBar extends StatelessWidget {
  const Sketch3DSelectionBar(this.session, {super.key});

  final Sketch3DSession session;

  /// With both its rows.
  static const double height = 2 * _row + 4;
  static const double _row = 42;

  @override
  Widget build(BuildContext context) {
    final drawing = session.drawing, state = drawing.state, ratio = session.slopeAsRatio, open = session.sizing, blamed = session.blamed;
    final theme = Theme.of(context), colors = theme.colorScheme;
    final about = aboutSelection(state, drawing.selection);
    // What is to blame comes first: it may be anywhere in the sketch.
    final first = [...blamed, ...drawing.selection];
    final sizes = {...first.map(state.sizeById).nonNulls, ...about.sizes};
    final relations = {...first.map(state.relationById).nonNulls, ...about.relations};
    final newSizes = session.sizesToAdd, newRelations = session.relationsToAdd, construction = session.isConstruction;
    final tools = [for (final tool in DrawTool.values) if (tool != DrawTool.draw && session.canStart(tool)) tool];
    final bend = drawing.selection.length == 1 ? bendRadius(state, drawing.selection.single) : null;

    Widget chip(Key key, String words, {required bool on, bool wrong = false, IconData? icon, required VoidCallback onTap}) => Padding(
          padding: const EdgeInsets.only(right: 6),
          child: RawChip(
            key: key,
            label: Text(words),
            avatar: icon == null ? null : Icon(icon, size: 16),
            selected: on,
            showCheckmark: false,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            side: wrong ? BorderSide(color: colors.error, width: 2) : null,
            onPressed: onTap,
          ),
        );
    Widget row(List<Widget> children) => SizedBox(
          height: _row,
          child: ListView(scrollDirection: Axis.horizontal, children: [for (final c in children) Center(child: c)]),
        );
    Widget words(String text) =>
        Padding(padding: const EdgeInsets.only(right: 8), child: Text(text, style: theme.textTheme.labelMedium?.copyWith(color: colors.onSurfaceVariant)));

    return Material(
      key: const ValueKey('sketch3d-selection-bar'),
      elevation: 8,
      color: colors.surface,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            Expanded(
              child: row([
                if (sizes.isEmpty && relations.isEmpty && bend == null) words('No sizes or relations'),
                if (bend != null)
                  chip(const ValueKey('sketch3d-has-bend'), 'Bend, radius ${plainNumber(bend, 2)} mm', on: false, onTap: () => session.startTool(DrawTool.bend)),
                for (final z in sizes)
                  chip(ValueKey('sketch3d-has-${z.id}'), sizeWords(z, ratio: ratio),
                      on: open?.size.id == z.id || drawing.selection.contains(z.id),
                      wrong: blamed.contains(z.id),
                      onTap: () => session.choose(z.id)),
                for (final r in relations)
                  chip(ValueKey('sketch3d-has-${r.id}'), relationWords(state, r),
                      on: drawing.selection.contains(r.id), wrong: blamed.contains(r.id), onTap: () => session.choose(r.id)),
              ]),
            ),
            if (construction != null)
              IconButton(
                  key: const ValueKey('sketch3d-construction'),
                  tooltip: construction ? 'Construction: on. Tap to make it a line of the part again' : 'Make it a construction line',
                  isSelected: construction,
                  icon: SvgIcon('assets/icons/ribbon/ribbon_make_construction.svg', color: construction ? colors.primary : colors.onSurface),
                  onPressed: session.toggleConstruction),
            IconButton(
                key: const ValueKey('sketch3d-delete'),
                tooltip: 'Delete',
                icon: SvgIcon('assets/icons/ribbon/ribbon_delete.svg', color: session.canDelete ? colors.onSurface : theme.disabledColor),
                onPressed: session.canDelete ? session.deleteSelection : null),
            IconButton(key: const ValueKey('sketch3d-select-none'), tooltip: 'Select none', icon: const Icon(Icons.close), onPressed: session.clearSelection),
          ]),
          if (session.instead != null || tools.isNotEmpty || newSizes.isNotEmpty || newRelations.isNotEmpty)
            row([
              if (session.instead case final r?)
                chip(const ValueKey('sketch3d-instead'), relationWords(state, r), on: true, icon: Icons.link, onTap: () => session.relate(r)),
              for (final tool in tools)
                chip(ValueKey('sketch3d-tool-${tool.name}'), tool.words, on: false, onTap: () => session.startTool(tool)),
              if (newSizes.isNotEmpty || newRelations.isNotEmpty) words('Add'),
              for (final z in newSizes)
                chip(ValueKey('sketch3d-add-${z.kind}${z.axis}${z.plane}'), sizeName(z),
                    icon: Icons.straighten, on: open != null && open.isNew && open.size.kind == z.kind && open.size.axis == z.axis && open.size.plane == z.plane, onTap: () => session.startSize(z)),
              for (final r in newRelations)
                chip(ValueKey('sketch3d-add-${r.kind}${r.axes}'), relationWords(state, r), icon: Icons.link, on: false, onTap: () => session.relate(r)),
            ]),
        ]),
      ),
    );
  }
}
