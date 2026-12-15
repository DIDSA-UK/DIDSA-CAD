import 'package:material_ui/material_ui.dart';

import 'selection_hit_test.dart';
import 'svg_icon.dart';
import 'keyboard_shortcuts.dart';

/// Bug report ("if one body is entirely inside another body, it cannot be
/// selected" - user-requested SOLIDWORKS-style "Select Other"): shown when
/// `PartViewport.onSelectOtherRequested` fires from a click-then-
/// click-and-hold gesture. Lists every [HoverHit] `hitTestAllCandidates`
/// found at that screen position (nearest first) so the user can reach one
/// the ordinary single-nearest-hit pick can never reach on its own - most
/// notably a Body fully enclosed inside another, which `hitTestBodies` can
/// never resolve from any camera angle (see that function's own doc
/// comment).
///
/// [onHighlight] fires as the user hovers/focuses a row, and once more with
/// `null` after the sheet closes - the caller (`PartScreen`) is expected to
/// feed it straight into `PartViewport.highlightOverride` so the
/// corresponding entity lights up live in the 3D view before the user
/// commits to it, mirroring SOLIDWORKS' own "Select Other" popup.
/// Non-modal Select Other (S1): drawn inside `PartScreen`'s own viewport Stack with no barrier, so pan / orbit / zoom keep
/// working while it is open. [anchor] is the viewport-local point of the gesture; on [desktop] the panel is a compact popup
/// next to it (clamped inside the viewport), otherwise a short bottom panel. It closes through [onClose] (row pick, X, Esc);
/// the screen also closes it on a viewport tap, a lens switch or a tool opening.
class SelectOtherPanel extends StatefulWidget {
  final List<HoverHit> candidates;
  final Map<String, String> bodyNames;
  final void Function(SelectionEntityRef entity) onSelect;
  final void Function(SelectionEntityRef? entity) onHighlight;
  final VoidCallback onClose;
  final Offset anchor;
  final bool desktop;

  const SelectOtherPanel({
    super.key,
    required this.candidates,
    required this.bodyNames,
    required this.onSelect,
    required this.onHighlight,
    required this.onClose,
    this.anchor = Offset.zero,
    this.desktop = false,
  });

  @override
  State<SelectOtherPanel> createState() => _SelectOtherPanelState();
}

class _SelectOtherPanelState extends State<SelectOtherPanel> {
  // On-device feedback ("when the list is open, press and hold on the list
  // item should highlight the object, single tap should select it and
  // close the list"): tracked locally (as well as fed up through
  // [SelectOtherSheet.onHighlight]) purely so the pressed row itself can
  // show a visible tint - on a touch device there is no cursor sitting
  // over the row the way a mouse hover would show one, so the row needs
  // its own feedback that something is being previewed.
  SelectionEntityRef? _previewedEntity;

  void _setPreview(SelectionEntityRef? entity) {
    setState(() => _previewedEntity = entity);
    widget.onHighlight(entity);
  }

  /// Popup width / max height on desktop.
  static const double kPopupWidth = 280;
  static const double kPopupMaxHeight = 320;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final body = _body(context, size);
        if (widget.desktop) {
          final height = (size.height - 8).clamp(0.0, kPopupMaxHeight).toDouble();
          final width = (size.width - 8).clamp(0.0, kPopupWidth).toDouble();
          final left = (widget.anchor.dx + 12).clamp(4.0, (size.width - width - 4).clamp(4.0, double.infinity)).toDouble();
          final top = (widget.anchor.dy + 12).clamp(4.0, (size.height - height - 4).clamp(4.0, double.infinity)).toDouble();
          return Stack(children: [
            Positioned(left: left, top: top, width: width, height: height, child: body),
          ]);
        }
        final height = (size.height * 0.3).clamp(120.0, size.height * 0.4).toDouble();
        return Stack(children: [
          Positioned(left: 0, right: 0, bottom: 0, height: height, child: body),
        ]);
      },
    );
  }

  Widget _body(BuildContext context, Size size) {
    return MouseRegion(
      // Moving the mouse back to the viewport clears the preview.
      onExit: (_) => _setPreview(null),
      child: Material(
        key: const ValueKey('select-other-panel'),
        elevation: 6,
        borderRadius: BorderRadius.circular(8),
        color: Theme.of(context).colorScheme.surface,
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            ToolPanelKeys(onCancel: widget.onClose),
            Padding(
              padding: const EdgeInsets.only(left: 12, right: 4),
              child: Row(
                children: [
                  Expanded(child: Text('Select Other', style: Theme.of(context).textTheme.titleSmall)),
                  IconButton(
                    key: const ValueKey('select-other-close'),
                    icon: const Icon(Icons.close, size: 18),
                    tooltip: 'Close',
                    visualDensity: VisualDensity.compact,
                    onPressed: widget.onClose,
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: widget.candidates.length,
                itemBuilder: (context, index) {
                  final entity = widget.candidates[index].entity;
                  // Single tap selects and closes; a long-press (touch) or hover (mouse) only previews.
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onLongPressStart: (_) => _setPreview(entity),
                    onLongPressMoveUpdate: (_) => _setPreview(entity),
                    onLongPressEnd: (_) => _setPreview(null),
                    onLongPressCancel: () => _setPreview(null),
                    onTap: () {
                      widget.onSelect(entity);
                      widget.onClose();
                    },
                    child: MouseRegion(
                      onEnter: (_) => _setPreview(entity),
                      child: ListTile(
                        dense: true,
                        tileColor: _previewedEntity == entity ? Theme.of(context).colorScheme.primaryContainer : null,
                        leading: _iconFor(entity.kind),
                        title: Text(_titleFor(entity)),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  // Mirrors `SelectionListDrawer`'s own `_iconFor`/`_labelFor`/`_titleFor` -
  // kept as this widget's own small copy rather than a shared export, since
  // this sheet only ever needs a lean subset (no removal affordance, no
  // sort order) and the two lists are never shown side by side.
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
      case SelectionEntityKind.sketchArc:
      case SelectionEntityKind.sketchEllipse:
      case SelectionEntityKind.sketchEllipseArc:
      case SelectionEntityKind.sketchSpline:
        return const SvgIcon('assets/icons/viewport/selection_sketch_circle.svg');
      case SelectionEntityKind.sketchText:
        return const SvgIcon('assets/icons/sketch_tools/sketch_tool_text.svg');
      case SelectionEntityKind.referencePlane:
      case SelectionEntityKind.createPlane:
        return const SvgIcon('assets/icons/viewport/selection_plane.svg');
      case SelectionEntityKind.sketchPatternMirrorInstance:
        return const SvgIcon('assets/icons/feature/feature_pattern.svg');
      // Assembly support Phase 4: mirrors `AssemblyTreePanel`'s own
      // Components-section icon, so a whole-component candidate reads the
      // same way here as it already does in the Assembly tree.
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

  String _titleFor(SelectionEntityRef entity) {
    // The origin (O3a): named as the tree names them ("Origin point", "X axis").
    if (entity.kind == SelectionEntityKind.originPoint) return 'Origin point';
    if (entity.kind == SelectionEntityKind.originAxis) return '${entity.originAxis.toUpperCase()} axis';
    if (entity.kind == SelectionEntityKind.body) {
      final id = entity.bodyId;
      return widget.bodyNames[id] ?? 'Body ${id.length > 8 ? id.substring(0, 8) : id}';
    }
    // Assembly support Phase 4: [entity.id] carries no meaning for a
    // component hit (see [SelectionEntityRef.occurrenceId]'s own doc
    // comment) - falling through to the generic `#${entity.id}` default
    // below would always print "#0", so this gets its own branch the same
    // way [SelectionEntityKind.body] already does above.
    if (entity.kind == SelectionEntityKind.component) {
      return widget.bodyNames[entity.occurrenceId] ?? 'Component';
    }
    if (entity.kind == SelectionEntityKind.sketchPoint ||
        entity.kind == SelectionEntityKind.sketchLine ||
        entity.kind == SelectionEntityKind.sketchCircle ||
        entity.kind == SelectionEntityKind.sketchArc ||
        entity.kind == SelectionEntityKind.sketchEllipse ||
        entity.kind == SelectionEntityKind.sketchEllipseArc ||
        entity.kind == SelectionEntityKind.sketchSpline ||
        entity.kind == SelectionEntityKind.sketchText) {
      final id = entity.sketchEntityId;
      return '${_labelFor(entity.kind)} #${id.length > 8 ? id.substring(0, 8) : id}';
    }
    // A Curve feature is picked as one whole unit ([entity.id] is always 0
    // and carries no meaning, same as [SelectionEntityKind.body]) - mirrors
    // the `body` case above, falling back to a truncated id the same way
    // if [widget.bodyNames] wasn't given the merged-in Curve names.
    if (entity.kind == SelectionEntityKind.curveFeature) {
      final id = entity.bodyId;
      return widget.bodyNames[id] ?? 'Curve ${id.length > 8 ? id.substring(0, 8) : id}';
    }
    return '${_labelFor(entity.kind)} #${entity.id}';
  }
}
