import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../layout/layout_mode.dart';

import 'selection_hit_test.dart';
import 'svg_icon.dart';

/// Stage 23 Item 5 (Fix 5): the persistent (non-modal) drawer listing every
/// currently-selected mesh entity - [PartScreen] decides when/where to show
/// this (gated on [selectedEntities] being non-empty); this widget always
/// renders its content. Removing the last entity is handled entirely by
/// that gating - once [onRemove] empties [selectedEntities], [PartScreen]
/// simply stops showing this widget, no separate "close" affordance needed.
///
/// Fix 5: a [DraggableScrollableSheet] (the project's stated drawer
/// convention) replaces the original fixed-height [ConstrainedBox] - it
/// starts small (`initialChildSize: 0.18`) rather than dominating the
/// screen, and the user can drag it open up to `maxChildSize: 0.4` to see
/// more of a long selection. [header] (the context action panel, see
/// [PartScreen]) renders above the entity list inside the same sheet, so the
/// two stay stacked together with no separate height bookkeeping. A right
/// padding clears the bottom-right FAB column (mode-toggle + Add FABs, see
/// [PartScreen]'s `Scaffold.floatingActionButton`) so the sheet's own
/// content - and its drag handle - are never partially hidden underneath it.
class SelectionListDrawer extends StatelessWidget {
  final Set<SelectionEntityRef> selectedEntities;
  final void Function(SelectionEntityRef entity) onRemove;
  final Widget? header;

  /// B3 revision: stable "Body 1"/"Body 2"... names shared with the feature
  /// tree's "Bodies" section (see `body_naming.dart`'s `bodyDisplayNames`) -
  /// replaces the previous "first 8 characters of body_id" truncation,
  /// which produced two identically-labelled rows for a split Body's two
  /// halves on-device (they share the same base id, only the `#N` suffix
  /// a truncation that short never reaches differs). Falls back to the old
  /// truncation for a bodyId this map doesn't cover (defensive only - every
  /// real call site now always supplies a complete map).
  final Map<String, String> bodyNames;

  /// The names of sketches whose points and lines are to say whose they are, by feature id.
  final Map<String, String> sketchNames;

  /// Bug report 2026-10-14, item 6: when non-null, an X ("Clear selection") at
  /// the top-right of the sheet, next to the drag handle, clears the whole
  /// selection (which closes the drawer, since [PartScreen] shows it only
  /// while something is selected). Previously the only way out was tapping
  /// empty space.
  final VoidCallback? onClearAll;

  /// Clears the bottom-right FAB column (each FAB is 56dp wide with 16dp of
  /// margin from the Scaffold edge) - matches the brief's example value.
  static const double _fabColumnClearance = 72;

  /// The height of the phone sheet's top row, the drag handle and the "Clear selection" X; [_handleRowHeight] is that of
  /// the handle alone.
  static const double _clearRowHeight = 40;
  static const double _handleRowHeight = 16;

  const SelectionListDrawer({
    super.key,
    required this.selectedEntities,
    required this.onRemove,
    this.header,
    this.bodyNames = const {},
    this.sketchNames = const {},
    this.onClearAll,
  });

  @override
  Widget build(BuildContext context) {
    if (selectedEntities.isEmpty) return const SizedBox.shrink();
    final entries = selectedEntities.toList()
      ..sort((a, b) {
        final kindOrder = a.kind.index.compareTo(b.kind.index);
        if (kindOrder != 0) return kindOrder;
        // Prompt A3: face/edge/vertex ids are only unique within one Body
        // (see SelectionEntityRef's doc comment), so bodyId is a required
        // tiebreak, not just id alone - otherwise two different Bodies'
        // "Face #3" entries would sort nondeterministically against each
        // other. For a Body-kind entry, id is always 0 (meaningless) and
        // bodyId alone already fully orders them.
        // Prompt C1: sketchPoint/sketchLine entries carry no bodyId/id at
        // all (always '' / 0) - sort by sketchFeatureId/sketchEntityId
        // instead, for the same "two different Sketches' entries shouldn't
        // sort nondeterministically against each other" reason.
        if (a.kind == SelectionEntityKind.sketchPoint || a.kind == SelectionEntityKind.sketchLine) {
          final featureOrder = a.sketchFeatureId.compareTo(b.sketchFeatureId);
          return featureOrder != 0 ? featureOrder : a.sketchEntityId.compareTo(b.sketchEntityId);
        }
        final bodyOrder = a.bodyId.compareTo(b.bodyId);
        return bodyOrder != 0 ? bodyOrder : a.id.compareTo(b.id);
      });
    return _buildSheet(
      context,
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final entity = entries[index];
        return ListTile(
          dense: true,
          leading: _iconFor(entity.kind),
          title: Text(_titleFor(entity)),
          trailing: IconButton(
            tooltip: 'Remove from selection',
            icon: const Icon(Icons.close, size: 18),
            onPressed: () => onRemove(entity),
          ),
        );
      },
    );
  }

  /// The shared sheet shell (drag handle + [header] + a list of rows).
  Widget _buildSheet(BuildContext context, {required int itemCount, required NullableIndexedWidgetBuilder itemBuilder}) {
    if (LayoutModeScope.isDesktop(context)) {
      return _buildDocked(context, itemCount: itemCount, itemBuilder: itemBuilder);
    }
    return LayoutBuilder(
      builder: (context, constraints) => DraggableScrollableSheet(
        // The X's row is higher than the handle alone, and what is under it stays as much in sight.
        initialChildSize:
            onClearAll == null ? 0.18 : math.min(0.4, 0.18 + (_clearRowHeight - _handleRowHeight) / constraints.maxHeight),
        minChildSize: 0.12,
        maxChildSize: 0.4,
        builder: (context, scrollController) {
          return SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.only(right: _fabColumnClearance),
              child: Material(
                elevation: 2,
                borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
                child: CustomScrollView(
                  // A single scrolling unit (drag handle + header + list, all
                  // as slivers sharing one scrollController) rather than a
                  // fixed-height Column topped by an Expanded ListView: with
                  // the old split, dragging the sheet down toward
                  // minChildSize could shrink it below the drag handle's +
                  // header's combined height, and Expanded can't go
                  // negative - Flutter clipped it to zero and still raised a
                  // "RenderFlex overflowed" warning. A CustomScrollView has
                  // no such fixed/flexible split to overflow: it just scrolls
                  // the header out of view instead.
                  controller: scrollController,
                  slivers: [
                    SliverToBoxAdapter(
                      child: onClearAll == null
                          ? const Padding(padding: EdgeInsets.symmetric(vertical: 6), child: Center(child: _DragHandle()))
                          : SizedBox(
                              // As high as the X's own button: any lower, and it is squeezed between the sheet's edge and
                              // [header], and can only be pressed in the strip left between them.
                              height: _clearRowHeight,
                              child: Stack(
                                children: [
                                  const Center(child: _DragHandle()),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: Padding(
                                      padding: const EdgeInsets.only(right: 8),
                                      child: IconButton(
                                        tooltip: 'Clear selection',
                                        icon: const Icon(Icons.close, size: 20),
                                        visualDensity: VisualDensity.compact,
                                        onPressed: onClearAll,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                    ),
                    if (header != null) SliverToBoxAdapter(child: header),
                    SliverList.builder(itemCount: itemCount, itemBuilder: itemBuilder),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// Desktop layout (D6): the same header, actions and list as a block docked under the tree in the left pane, rather
  /// than a draggable sheet over the viewport.
  Widget _buildDocked(BuildContext context, {required int itemCount, required NullableIndexedWidgetBuilder itemBuilder}) {
    final theme = Theme.of(context);
    return Material(
      key: const ValueKey('docked-selection'),
      elevation: 0,
      color: theme.colorScheme.surfaceContainerLow,
      child: Container(
        decoration: BoxDecoration(border: Border(top: BorderSide(color: theme.colorScheme.outlineVariant))),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 4, 0),
              child: Row(
                children: [
                  Expanded(child: Text('Selection ($itemCount)', style: theme.textTheme.titleSmall)),
                  if (onClearAll != null)
                    IconButton(
                      tooltip: 'Clear selection',
                      icon: const Icon(Icons.close, size: 18),
                      visualDensity: VisualDensity.compact,
                      onPressed: onClearAll,
                    ),
                ],
              ),
            ),
            if (header != null) header!,
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 180),
              child: ListView.builder(shrinkWrap: true, itemCount: itemCount, itemBuilder: itemBuilder),
            ),
          ],
        ),
      ),
    );
  }

  // No delivered icon covers `sketchLine`, so it alone stays a Material
  // glyph - every other case has a matching `assets/icons/viewport/` SVG.
  Widget _iconFor(SelectionEntityKind kind) {
    switch (kind) {
      case SelectionEntityKind.face:
        return const SvgIcon('assets/icons/viewport/selection_face.svg');
      case SelectionEntityKind.edge:
        return const SvgIcon('assets/icons/viewport/selection_edge.svg');
      case SelectionEntityKind.vertex:
        return const SvgIcon('assets/icons/viewport/selection_vertex.svg');
      case SelectionEntityKind.body:
        return const SvgIcon('assets/icons/viewport/selection_body.svg');
      case SelectionEntityKind.sketchPoint:
        return const SvgIcon('assets/icons/viewport/selection_sketch_point.svg');
      case SelectionEntityKind.sketchLine:
        return const Icon(Icons.timeline);
      case SelectionEntityKind.sketchCircle:
        return const SvgIcon('assets/icons/viewport/selection_sketch_circle.svg');
      case SelectionEntityKind.sketchArc:
      case SelectionEntityKind.sketchEllipse:
      case SelectionEntityKind.sketchEllipseArc:
      case SelectionEntityKind.sketchSpline:
        // P33: no dedicated icon exists for these yet - the Circle glyph
        // reads as "a curved Sketch entity" closely enough until one does,
        // same fallback reasoning `sketchLine`'s own Material glyph note
        // above already established for this list.
        return const SvgIcon('assets/icons/viewport/selection_sketch_circle.svg');
      case SelectionEntityKind.sketchText:
        // Unlike sketchArc/sketchEllipse/sketchEllipseArc/sketchSpline above, a real,
        // dedicated icon already exists - the same one the Text draw tool
        // itself uses in the speed dial.
        return const SvgIcon('assets/icons/sketch_tools/sketch_tool_text.svg');
      case SelectionEntityKind.referencePlane:
      case SelectionEntityKind.createPlane:
        return const SvgIcon('assets/icons/viewport/selection_plane.svg');
      case SelectionEntityKind.sketchPatternMirrorInstance:
        // Reuses the 3D Pattern feature's own glyph - the same fallback
        // `sketch_ribbon.dart`'s own "Edit Pattern"/"Edit Mirror" chips
        // already use for this identical concept on the 2D-canvas side, no
        // dedicated icon exists for either.
        return const SvgIcon('assets/icons/feature/feature_pattern.svg');
      // Assembly support Phase 4: mirrors `AssemblyTreePanel`'s/
      // `select_other_sheet.dart`'s own Component icon.
      case SelectionEntityKind.component:
        return const Icon(Icons.view_in_ar_outlined);
      // A Curve feature (Helix/Intersection curve) hit-tests via the same
      // edge mechanism as an ordinary Body edge (see `hitTestBodies`'s own
      // `body.isCurve` branch) - reuses that same edge icon.
      case SelectionEntityKind.curveFeature:
        return const SvgIcon('assets/icons/viewport/selection_edge.svg');
      // The origin (O3a): the point reads as a vertex, an axis as an edge (a line).
      case SelectionEntityKind.originPoint:
        return const SvgIcon('assets/icons/viewport/selection_vertex.svg');
      case SelectionEntityKind.originAxis:
        return const Icon(Icons.timeline);
    }
  }

  String _labelFor(SelectionEntityKind kind) {
    switch (kind) {
      case SelectionEntityKind.face:
        return 'Face';
      case SelectionEntityKind.edge:
        return 'Edge';
      case SelectionEntityKind.vertex:
        return 'Vertex';
      case SelectionEntityKind.body:
        return 'Body';
      case SelectionEntityKind.sketchPoint:
        return 'Sketch Point';
      case SelectionEntityKind.sketchLine:
        return 'Sketch Line';
      case SelectionEntityKind.sketchCircle:
        return 'Sketch Circle';
      case SelectionEntityKind.sketchArc:
        return 'Sketch Arc';
      case SelectionEntityKind.sketchEllipse:
        return 'Sketch Ellipse';
      case SelectionEntityKind.sketchEllipseArc:
        return 'Sketch Ellipse Arc';
      case SelectionEntityKind.sketchSpline:
        return 'Sketch Spline';
      case SelectionEntityKind.sketchText:
        return 'Sketch Text';
      case SelectionEntityKind.referencePlane:
      case SelectionEntityKind.createPlane:
        return 'Plane';
      case SelectionEntityKind.sketchPatternMirrorInstance:
        // This drawer only ever sees a bare `SelectionEntityKind`, with no
        // way to tell a Pattern instance from a Mirror one apart (unlike
        // `sketch_ribbon.dart`'s own 2D-canvas equivalent, which checks the
        // richer `SelectionKind` enum instead) - a generic label rather
        // than guessing.
        return 'Pattern/Mirror';
      case SelectionEntityKind.component:
        return 'Component';
      case SelectionEntityKind.curveFeature:
        return 'Curve';
      case SelectionEntityKind.originPoint:
        return 'Origin point';
      case SelectionEntityKind.originAxis:
        return 'Origin axis';
    }
  }

  /// Prompt A3: a Body entry has no meaningful [SelectionEntityRef.id] (see
  /// its doc comment). B3 revision: names come from [bodyNames] (shared
  /// with the feature tree's "Bodies" section) rather than a raw id
  /// truncation, so e.g. a split Body's two halves read as "Body 1"/
  /// "Body 2" instead of two identical truncated-id rows.
  ///
  /// Prompt C1: a sketchPoint/sketchLine entry has its own real backend
  /// UUID (`entity.sketchEntityId`), not the small dense int [_labelFor]'s
  /// other rows key off - shortened the same "first 8 characters" way
  /// [bodyNames]'s own fallback does, for the same "too long to read at a
  /// glance" reason.
  String _titleFor(SelectionEntityRef entity) {
    // The origin (O3a): named as the tree names them ("Origin point", "X axis").
    if (entity.kind == SelectionEntityKind.originPoint) return 'Origin point';
    if (entity.kind == SelectionEntityKind.originAxis) return '${entity.originAxis.toUpperCase()} axis';
    if (entity.kind == SelectionEntityKind.body) {
      final id = entity.bodyId;
      return bodyNames[id] ?? 'Body ${id.length > 8 ? id.substring(0, 8) : id}';
    }
    // A Curve feature is picked as one whole unit (see its own doc comment,
    // `bodyId` alone is its identity) - mirrors the `body` case immediately
    // above exactly, just against [bodyNames]' own merged-in Curve names
    // (see `PartScreen._selectionBodyNames`'s own doc comment).
    if (entity.kind == SelectionEntityKind.curveFeature) {
      final id = entity.bodyId;
      return bodyNames[id] ?? 'Curve ${id.length > 8 ? id.substring(0, 8) : id}';
    }
    if (entity.kind == SelectionEntityKind.sketchPoint || entity.kind == SelectionEntityKind.sketchLine) {
      if (sketchNames[entity.sketchFeatureId] case final name?) return '$name, ${entity.kind == SelectionEntityKind.sketchLine ? 'line' : 'point'}';
      final id = entity.sketchEntityId;
      return '${_labelFor(entity.kind)} #${id.length > 8 ? id.substring(0, 8) : id}';
    }
    // C5: a referencePlane entity names its fixed plane directly ("Plane
    // XY"); a createPlane entity has no human-readable name of its own
    // (unlike Bodies, there's no equivalent `planeNames` map threaded
    // through here) so it falls back to the same truncated-id convention
    // [bodyNames]'s own fallback above uses.
    if (entity.kind == SelectionEntityKind.referencePlane) {
      return 'Plane ${entity.referencePlaneKind?.name.toUpperCase() ?? ''}';
    }
    if (entity.kind == SelectionEntityKind.createPlane) {
      final id = entity.planeFeatureId;
      return 'Plane #${id.length > 8 ? id.substring(0, 8) : id}';
    }
    // Assembly support Phase 4: same "entity.id carries no meaning" reason
    // `select_other_sheet.dart`'s own [SelectionEntityKind.component] branch
    // documents.
    if (entity.kind == SelectionEntityKind.component) {
      final id = entity.occurrenceId;
      return bodyNames[id] ?? 'Component';
    }
    return '${_labelFor(entity.kind)} #${entity.id}';
  }
}

/// A small grab-handle bar hinting that the sheet above is draggable -
/// purely decorative, no gesture handling of its own (the sheet itself
/// already responds to drag anywhere on its content).
class _DragHandle extends StatelessWidget {
  const _DragHandle();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 32,
      height: 4,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.outlineVariant,
        borderRadius: BorderRadius.circular(2),
      ),
    );
  }
}
