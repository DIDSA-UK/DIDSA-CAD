import 'package:material_ui/material_ui.dart';

import 'selection_actions.dart';
import 'selection_breadcrumbs.dart';
import 'selection_hit_test.dart';

/// A button of the panel that is about a whole feature: [FeatureContextMenuAction]'s, for what is selected.
typedef SelectionFeatureButton = ({String label, VoidCallback? onPressed});

/// Stage 23 Item 6: the compact horizontal row of operations available for
/// the current selection, shown directly above [SelectionListDrawer] -
/// reflects [contextActionsFor]'s composition table. [PartScreen] decides
/// when/where to show this (gated on [selectedEntities] being non-empty);
/// this widget itself always renders its content, leaving visibility/
/// positioning to the caller, the same split [SelectionListDrawer] uses.
///
/// C2 is the first to wire a real callback (Create Plane); Prompt D wires
/// Fillet; Prompt E wires Chamfer.
///
/// Bug fix (on-device feedback: the breadcrumb bar used to float over the
/// 3D viewport as its own overlay, obscuring part of [SelectionListDrawer]'s
/// own sheet no matter where it sat): [SelectionBreadcrumbBar] now renders
/// as this panel's own leading row, above the action-button row, sharing
/// this panel's [Material]/padding instead of floating separately - see
/// [breadcrumbEntity].
class SelectionContextPanel extends StatelessWidget {
  final Set<SelectionEntityRef> selectedEntities;

  /// C2: threaded through to [contextActionsFor] so its one sketch-entity
  /// combo (a Line + the Point that's its own endpoint) can actually be
  /// told apart from a Line + some other, unrelated Point - see
  /// [PointOnLineChecker]'s own doc comment for why this has to be a
  /// callback rather than something [contextActionsFor] can work out from
  /// [SelectionEntityRef] alone.
  final PointOnLineChecker? isPointOnLine;

  /// On-device feedback ("allow 'point and curve' as a valid combination to
  /// create a plane, on point and normal to arc"): [isPointOnLine]'s
  /// Arc-shaped sibling, threaded through to [contextActionsFor] the same
  /// way - see [PointOnArcChecker]'s own doc comment.
  final PointOnArcChecker? isPointOnArc;

  /// Threaded through to [contextActionsFor]: the server makes a plane square to a line.
  final bool squareToLine;

  /// Bug fix (on-device feedback): threaded through to [contextActionsFor]
  /// so a lone curved face's own Create Plane/New Sketch on Face entries
  /// can be left off entirely - see [FacePlanarityChecker]'s own doc
  /// comment.
  final FacePlanarityChecker? isFacePlanar;

  /// Bug fix (on-device feedback): threaded through to [contextActionsFor]
  /// so a lone Surface face's own Chamfer/Fillet entries can be left off
  /// entirely - see [FaceSolidityChecker]'s own doc comment.
  final FaceSolidityChecker? isSolidBody;

  /// C2/C3/C4: fired when the user taps an *enabled* Create Plane button -
  /// never called for a disabled/placeholder one. [PartScreen] inspects
  /// [selectedEntities] itself to decide which of the six flows to open,
  /// rather than this panel trying to encode that choice in the callback's
  /// signature.
  final VoidCallback? onCreatePlane;

  /// Prompt D: fired when the user taps an *enabled* Fillet button - mirrors
  /// [onCreatePlane]'s own "never called for a disabled one" contract.
  final VoidCallback? onFillet;

  /// Prompt E: fired when the user taps an *enabled* Chamfer button - same
  /// "never called for a disabled one" contract as [onFillet].
  final VoidCallback? onChamfer;

  /// On-device feedback: fired when the user taps an *enabled* "New Sketch
  /// on Face" button (a single Body face selected) - same "never called for
  /// a disabled one" contract as [onFillet]/[onChamfer].
  final VoidCallback? onNewSketchOnFace;

  /// On-device feedback (bug fix): fired when the user taps an *enabled*
  /// "New Sketch" button (a single reference plane or existing Plane
  /// selected) - mirrors [onNewSketchOnFace]'s own contract, split into its
  /// own callback since [PartScreen] resolves it differently (a
  /// [SelectionEntityKind.referencePlane]/[SelectionEntityKind.createPlane]
  /// needs no new Plane Feature created first, unlike a Body face).
  final VoidCallback? onNewSketch;

  /// Pattern/Mirror scoping's Phase 1: fired when the user taps an
  /// *enabled* Mirror button (a single Body selected - see
  /// `selection_actions.dart`'s `contextActionsFor`) - same "never called
  /// for a disabled one" contract as [onFillet]/[onChamfer].
  final VoidCallback? onMirror;

  /// Pattern/Mirror scoping's Phase 2: fired when the user taps an
  /// *enabled* Pattern button (a single Body selected - see
  /// `selection_actions.dart`'s `contextActionsFor`) - same "never called
  /// for a disabled one" contract as [onMirror].
  final VoidCallback? onPattern;

  /// Direct Editing family (first entry): fired when the user taps an
  /// *enabled* Delete Body button (one or more Bodies selected, nothing
  /// else - see `selection_actions.dart`'s `contextActionsFor`) - same
  /// "never called for a disabled one" contract as [onMirror]/[onPattern].
  final VoidCallback? onDeleteBody;

  /// Direct Editing family (second entry): fired when the user taps an
  /// *enabled* Scale button (exactly one Body selected, nothing else - see
  /// `selection_actions.dart`'s `contextActionsFor`) - same "never called
  /// for a disabled one" contract as [onDeleteBody].
  final VoidCallback? onScaleBody;

  /// Direct Editing family (third entry, "Move/Copy Body"): fired when the
  /// user taps an *enabled* Move Body button (exactly one Body selected,
  /// nothing else - see `selection_actions.dart`'s `contextActionsFor`) -
  /// same "never called for a disabled one" contract as [onScaleBody].
  final VoidCallback? onMoveBody;

  /// Direct Editing family (fourth entry): fired when the user taps an
  /// *enabled* Delete Face button (a single planar face of a solid Body
  /// selected, nothing else - see `selection_actions.dart`'s
  /// `contextActionsFor`) - same "never called for a disabled one"
  /// contract as [onChamfer]/[onFillet].
  final VoidCallback? onDeleteFace;

  /// Direct Editing family (fifth/last entry): fired when the user taps an
  /// *enabled* Move Face button - same gating/contract as [onDeleteFace].
  final VoidCallback? onMoveFace;

  /// Shell: fired when the user taps an *enabled* Shell button (exactly one
  /// solid Body selected, nothing else - that Body is the one hollowed, and
  /// its faces to open are then picked from inside the Shell panel) - same
  /// gating/contract as [onScaleBody].
  final VoidCallback? onShell;

  /// Fired when the user taps Wrap (a single curved face selected): the sketch to lay on it is picked next.
  final VoidCallback? onWrap;

  /// What can be done with the feature that is selected (a 3D sketch), in front of what can be done with the entity, and after it.
  final List<SelectionFeatureButton> featureButtons;
  final List<SelectionFeatureButton> moreFeatureButtons;

  /// [SelectionBreadcrumbBar.entity] - the one selected entity to show a
  /// breadcrumb row for, or `null` to hide it entirely (see that class's
  /// own doc comment for when [PartScreen] passes a real value). Independent
  /// of [selectedEntities]/[contextActionsFor]'s own action row below - a
  /// selection with zero context actions (e.g. a lone edge) still gets its
  /// breadcrumb row if it qualifies.
  final SelectionEntityRef? breadcrumbEntity;

  /// [SelectionBreadcrumbBar.onSelect]'s own call site.
  final ValueChanged<SelectionEntityRef>? onBreadcrumbSelect;

  /// [SelectionBreadcrumbBar.onPreview]'s own call site.
  final ValueChanged<SelectionEntityRef?>? onBreadcrumbPreview;

  const SelectionContextPanel({
    super.key,
    required this.selectedEntities,
    this.isPointOnLine,
    this.isPointOnArc,
    this.squareToLine = false,
    this.isFacePlanar,
    this.isSolidBody,
    this.onCreatePlane,
    this.onFillet,
    this.onChamfer,
    this.onNewSketchOnFace,
    this.onNewSketch,
    this.onMirror,
    this.onPattern,
    this.onDeleteBody,
    this.onScaleBody,
    this.onMoveBody,
    this.onDeleteFace,
    this.onMoveFace,
    this.onShell,
    this.onWrap,
    this.featureButtons = const [],
    this.moreFeatureButtons = const [],
    this.breadcrumbEntity,
    this.onBreadcrumbSelect,
    this.onBreadcrumbPreview,
  });

  @override
  Widget build(BuildContext context) {
    final actions = contextActionsFor(
      selectedEntities,
      isPointOnLine: isPointOnLine,
      isPointOnArc: isPointOnArc,
      isFacePlanar: isFacePlanar,
      isSolidBody: isSolidBody,
      squareToLine: squareToLine,
    );
    final entity = breadcrumbEntity;
    final hasBreadcrumb = entity != null && breadcrumbTiersFor(entity).length >= 2;
    final buttons = [
      for (final button in featureButtons) _buildFeatureButton(button),
      for (final action in actions) _buildActionButton(action),
      for (final button in moreFeatureButtons) _buildFeatureButton(button),
    ];
    if (buttons.isEmpty && !hasBreadcrumb) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Material(
        elevation: 2,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (hasBreadcrumb)
                Padding(
                  padding: EdgeInsets.only(bottom: buttons.isEmpty ? 0 : 6),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SelectionBreadcrumbBar(
                      // `hasBreadcrumb`'s own `entity != null && ...` already
                      // promotes `entity` to non-null here - Dart's flow
                      // analysis tracks that through this `final bool`.
                      entity: entity,
                      onSelect: (target) => onBreadcrumbSelect?.call(target),
                      onPreview: (target) => onBreadcrumbPreview?.call(target),
                    ),
                  ),
                ),
              if (buttons.isNotEmpty)
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final button in buttons)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: button,
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFeatureButton(SelectionFeatureButton button) => OutlinedButton(
        key: ValueKey('selection-feature-${button.label}'),
        onPressed: button.onPressed,
        // Narrow, so that the first four are in sight on a phone.
        style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10), minimumSize: const Size(0, 40)),
        child: Text(button.label),
      );

  /// Prompt D: wraps the button in a [Tooltip] only when
  /// [SelectionContextAction.disabledReason] is set - every other action
  /// (enabled, or disabled with no reason at all - the "not built yet"
  /// scaffolded case) renders the plain button, so hovering/long-pressing
  /// it doesn't pop up an empty tooltip.
  Widget _buildActionButton(SelectionContextAction action) {
    final button = OutlinedButton(
      onPressed: _callbackFor(action),
      child: Text(action.label),
    );
    final reason = action.disabledReason;
    return reason == null ? button : Tooltip(message: reason, child: button);
  }

  /// C2/C3/C4/D/E: 'Create Plane'/'Fillet'/'Chamfer' only ever get a real
  /// callback when [SelectionContextAction.enabled] is true - every other
  /// action stays null, kept as a per-action switch so each future CAD
  /// operation gets its own callback site.
  VoidCallback? _callbackFor(SelectionContextAction action) {
    switch (action.label) {
      case 'Chamfer':
        return action.enabled ? onChamfer : null;
      case 'Fillet':
        return action.enabled ? onFillet : null;
      case 'Create Plane':
      case 'Create Plane (Midplane)':
      case 'Create Plane (Normal to Edge Through Vertex)':
      case 'Create Plane (Parallel to Face Through Vertex)':
      case 'Create Plane (Three Points)':
        return action.enabled ? onCreatePlane : null;
      case 'New Sketch on Face':
        return action.enabled ? onNewSketchOnFace : null;
      case 'New Sketch':
        return action.enabled ? onNewSketch : null;
      case 'Mirror':
        return action.enabled ? onMirror : null;
      case 'Pattern':
        return action.enabled ? onPattern : null;
      case 'Delete Body':
        return action.enabled ? onDeleteBody : null;
      case 'Scale':
        return action.enabled ? onScaleBody : null;
      case 'Move Body':
        return action.enabled ? onMoveBody : null;
      case 'Delete Face':
        return action.enabled ? onDeleteFace : null;
      case 'Move Face':
        return action.enabled ? onMoveFace : null;
      case 'Shell':
        return action.enabled ? onShell : null;
      case 'Wrap':
        return action.enabled ? onWrap : null;
      default:
        return null;
    }
  }
}
