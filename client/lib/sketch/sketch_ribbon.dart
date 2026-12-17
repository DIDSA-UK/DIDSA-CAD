import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'dimension_text.dart';
import 'sketch_controller.dart';

/// The contextual action panel for whatever is currently selected (one or
/// more entities, see [SketchController.selectionSet]), or for the idle
/// canvas itself when nothing is selected - slides in from the left edge
/// whenever a bare tap on the canvas (see
/// [SketchController.handleCanvasTap]) results in a selection, or lands on
/// blank idle-canvas space. A separate concern from [SketchSpeedDial]
/// (which chooses what to draw, not what to act on) - kept as its own
/// widget rather than merged into it.
class SketchRibbon extends StatelessWidget {
  final SketchController controller;

  const SketchRibbon({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        // Only pinned to the top-left corner (not stretched edge-to-edge
        // via top:0/bottom:0) so the panel shrink-wraps to its own content
        // height instead of covering the full canvas height.
        return Align(
          alignment: Alignment.topLeft,
          child: ClipRect(
            child: AnimatedSlide(
              offset: controller.ribbonVisible ? Offset.zero : const Offset(-1.05, 0),
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOut,
              child: SafeArea(
                bottom: false,
                child: Material(
                  elevation: 4,
                  borderRadius: const BorderRadius.only(
                    topRight: Radius.circular(12),
                    bottomRight: Radius.circular(12),
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 220, maxWidth: 320),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _RibbonHeader(text: _heading(), onClose: controller.closeRibbon),
                          _body(context),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  String _heading() {
    final selectionSet = controller.selectionSet;
    if (selectionSet.isEmpty) return 'Sketch';
    if (selectionSet.length > 1) return '${selectionSet.length} selected';
    // W1: a linked offset's dimension.
    if (selectionSet.first.kind == SelectionKind.constraint && controller.isOffsetGroupId(selectionSet.first.id)) return 'Offset distance selected';
    return switch (selectionSet.first.kind) {
      SelectionKind.point => 'Point selected',
      SelectionKind.line => 'Line selected',
      SelectionKind.circle => 'Circle selected',
      SelectionKind.arc => 'Arc selected',
      SelectionKind.ellipse => 'Ellipse selected',
      SelectionKind.ellipseArc => 'Ellipse Arc selected',
      SelectionKind.spline => 'Spline selected',
      SelectionKind.text => 'Text selected',
      SelectionKind.constraint => 'Constraint selected',
      SelectionKind.patternInstance => 'Pattern selected',
      SelectionKind.mirrorInstance => 'Mirror selected',
    };
  }

  Widget _body(BuildContext context) {
    final selectionSet = controller.selectionSet;
    // Stage 23d: the ribbon can no longer be opened with an empty selection
    // (tapping blank canvas is now a no-op - see
    // SketchController._handleSelectTap), so this is unreachable in
    // practice.
    if (selectionSet.isEmpty) {
      return const SizedBox.shrink();
    }

    final blockedReason =
        selectionSet.length == 1 &&
                (selectionSet.first.kind == SelectionKind.point || selectionSet.first.kind == SelectionKind.line)
            ? controller.selectedPointDeleteBlockedReason
            : null;
    final singlePatternOrMirrorIsMirror =
        selectionSet.length == 1 && selectionSet.first.kind == SelectionKind.mirrorInstance;
    final isSinglePatternOrMirrorSelection = selectionSet.length == 1 &&
        (selectionSet.first.kind == SelectionKind.patternInstance ||
            selectionSet.first.kind == SelectionKind.mirrorInstance);
    final constructionToggles = controller.availableConstructionToggles;
    final fixToggles = controller.availableFixToggles;

    // Reference-identity overhaul: a selected Point (or a Line / Arc ending on one) whose body corner is lost or may have moved.
    final flaggedReferences = controller.flaggedReferencePointsInSelection;
    final movedReferences = [
      for (final id in flaggedReferences)
        if (controller.referenceStatusOf(id)?.isPotentiallyMoved ?? false) id,
    ];

    final chips = <Widget>[
      if (flaggedReferences.isNotEmpty)
        _RibbonActionChip(
          svgAsset: 'assets/icons/ribbon/ribbon_coincident.svg',
          label: 'Re-attach',
          tooltip: controller.describeReferenceProblem(flaggedReferences.first),
          onTap: controller.busy ? null : () => controller.beginReattach(flaggedReferences.first),
        ),
      if (movedReferences.isNotEmpty)
        _RibbonActionChip(
          svgAsset: 'assets/icons/ribbon/ribbon_apply.svg',
          label: 'Keep',
          tooltip: 'This is the right corner: stop flagging it.',
          onTap: controller.busy
              ? null
              : () async {
                  for (final id in movedReferences) {
                    await controller.confirmReference(id);
                  }
                },
        ),
      // Stage 19b item 6: only meaningful for a single selected Line -
      // inserted first/leftmost per the brief, ahead of Make Construction.
      if (selectionSet.length == 1 && selectionSet.first.kind == SelectionKind.line)
        _RibbonActionChip(
          svgAsset: 'assets/icons/ribbon/ribbon_length.svg',
          label: 'Length',
          onTap: controller.busy
              ? null
              : () => _showSetLengthDialog(context, controller, selectionSet.first.id),
        ),
      // Sketcher-roadmap Phase 9 v1 (Offset Entities): a single selected
      // Line/Circle/Arc offers "Offset" - creates a new, real, parallel
      // (or concentric) copy at a signed distance. See `SketchController.
      // offsetLine`/`offsetCircle`/`offsetArc`'s own doc comments for the
      // sign convention per entity kind.
      if (selectionSet.length == 1 &&
          (selectionSet.first.kind == SelectionKind.line ||
              selectionSet.first.kind == SelectionKind.circle ||
              selectionSet.first.kind == SelectionKind.arc))
        _RibbonActionChip(
          svgAsset: 'assets/icons/ribbon/ribbon_offset.svg',
          label: 'Offset',
          onTap: controller.busy
              ? null
              : () => showOffsetDialogFor(context, controller, selectionSet.first),
        ),
      // A Text entity has no draggable/tap-driven way to change its own
      // content/size/rotation at all (unlike every geometric entity here,
      // whose shape comes from its Points) - this is its only edit entry
      // point, mirroring the Line direct-edit chip above.
      if (selectionSet.length == 1 && selectionSet.first.kind == SelectionKind.text)
        _RibbonActionChip(
          svgAsset: 'assets/icons/ribbon/ribbon_edit_text.svg',
          label: 'Edit Text',
          onTap: controller.busy ? null : () => controller.openTextBar(selectionSet.first.id),
        ),
      // On-device feedback: now works across a multi-entity selection (not
      // just exactly one Line/Circle/etc), applying to every applicable
      // entity in the selection at once - see [SketchController.
      // availableConstructionToggles]'s own doc comment. Both chips render
      // simultaneously when the selection mixes construction and solid
      // entities, since there's no single "next state" to toggle to at
      // that point.
      if (constructionToggles.showMakeConstruction)
        _RibbonActionChip(
          svgAsset: 'assets/icons/ribbon/ribbon_make_construction.svg',
          label: 'Make Const.',
          onTap: controller.busy ? null : () => controller.setSelectedConstruction(true),
        ),
      if (constructionToggles.showMakeSolid)
        _RibbonActionChip(
          svgAsset: 'assets/icons/ribbon/ribbon_make_construction.svg',
          label: 'Make Solid',
          onTap: controller.busy ? null : () => controller.setSelectedConstruction(false),
        ),
      // The sketcher's "Fix" constraint - deployable to any entity (Point,
      // Line, Circle, Arc, ...), not gated behind a specific selection-pair
      // shape the way [SketchController.availableConstraintOptions]' own
      // table is, so it's offered here as its own always-available toggle
      // pair instead - same "both can show at once for a mixed selection"
      // shape as Make-Construction/Make-Solid above.
      // Bug report 2026-12-16 W1: the touch path to "Dissolve offset" (the right-click menu has it too), on the group's label or any member.
      if (controller.selectedOffsetGroupId case final groupId?)
        _RibbonActionChip(
          svgAsset: 'assets/icons/ribbon/ribbon_offset.svg',
          label: 'Dissolve offset',
          tooltip: 'Keep the geometry where it is and drop its link to the source',
          onTap: controller.busy ? null : () => controller.dissolveOffsetGroup(groupId),
        ),
      if (fixToggles.showFix)
        _RibbonActionChip(
          svgAsset: _svgAssetFor(ConstraintOptionType.fix),
          label: 'Fix',
          onTap: controller.busy ? null : () => controller.fixSelected(),
        ),
      if (fixToggles.showUnfix)
        _RibbonActionChip(
          svgAsset: _svgAssetFor(ConstraintOptionType.unfix),
          label: 'Unfix',
          onTap: controller.busy ? null : () => controller.unfixSelected(),
        ),
      for (final option in controller.availableConstraintOptions)
        _RibbonActionChip(
          svgAsset: _svgAssetFor(option.type),
          label: option.label,
          onTap: option.wired && !controller.busy
              ? () => controller.applyConstraintOption(option.type)
              : null,
        ),
      // On-device feedback ("the patterned entity is not selectable and
      // therefore not deletable. when a patterned entity is selected the
      // context menu should offer 'edit pattern' and 'delete pattern'"):
      // a Pattern/Mirror instance edits/deletes as a whole (see
      // `SketchController.startEditingPatternInstance`/
      // [deletePatternInstanceById]'s own doc comments - there is no
      // individual derived copy to act on independently), so it gets its
      // own dedicated chips instead of the generic Delete chip below
      // (which only ever acts on real geometry via [deleteSelected]).
      if (isSinglePatternOrMirrorSelection) ...[
        _RibbonActionChip(
          svgAsset: 'assets/icons/feature/feature_pattern.svg',
          label: singlePatternOrMirrorIsMirror ? 'Edit Mirror' : 'Edit Pattern',
          onTap: controller.busy
              ? null
              : () => singlePatternOrMirrorIsMirror
                  ? controller.startEditingMirrorInstance(selectionSet.first.id)
                  : controller.startEditingPatternInstance(selectionSet.first.id),
        ),
        _RibbonActionChip(
          svgAsset: 'assets/icons/ribbon/ribbon_delete.svg',
          label: singlePatternOrMirrorIsMirror ? 'Delete Mirror' : 'Delete Pattern',
          onTap: controller.busy
              ? null
              : () => singlePatternOrMirrorIsMirror
                  ? controller.deleteMirrorInstanceById(selectionSet.first.id)
                  : controller.deletePatternInstanceById(selectionSet.first.id),
        ),
      ] else
        _RibbonActionChip(
          svgAsset: 'assets/icons/ribbon/ribbon_delete.svg',
          label: 'Delete',
          tooltip: blockedReason,
          onTap: blockedReason == null && !controller.busy
              ? () => confirmAndDeleteSketchSelection(context, controller)
              : null,
        ),
    ];

    final chipRow = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: chips),
      ),
    );

    final radiusDiameterId = controller.selectedRadiusDiameterConstraintId;
    final axisId = controller.selectedEllipseAxisConstraintId;
    final content = !controller.selectedConstraintHasValue
        ? chipRow
        : Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (radiusDiameterId != null)
                _RadiusDiameterToggle(controller: controller, constraintId: radiusDiameterId),
              // F4 / C4: an ellipse axis reads as the full axis (tip to tip) or the semi-axis (centre to tip), as a circle reads as diameter or radius.
              if (axisId != null) _AxisToggle(controller: controller, constraintId: axisId),
              _ConstraintValueEditor(controller: controller),
              chipRow,
            ],
          );

    // Stage 23h: only once 2+ entities are actually selected - a lone
    // selection is already named by this panel's own heading (see
    // [_heading]), so a one-row list repeating it would be redundant.
    if (selectionSet.length < 2) return content;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _SelectedEntitiesList(controller: controller),
        const Divider(height: 1),
        content,
      ],
    );
  }

  String _svgAssetFor(ConstraintOptionType type) => sketchConstraintSvgAsset(type);
}

/// The ribbon glyph for a constraint chip (desktop input D4: the right-click menu reuses it).
String sketchConstraintSvgAsset(ConstraintOptionType type) {
  return switch (type) {
    ConstraintOptionType.vertical => 'assets/icons/ribbon/ribbon_vertical.svg',
    ConstraintOptionType.horizontal => 'assets/icons/ribbon/ribbon_horizontal.svg',
    ConstraintOptionType.parallel => 'assets/icons/ribbon/ribbon_parallel.svg',
    ConstraintOptionType.perpendicular => 'assets/icons/ribbon/ribbon_perpendicular.svg',
    ConstraintOptionType.equalLength => 'assets/icons/ribbon/ribbon_equal_length.svg',
    ConstraintOptionType.coincident => 'assets/icons/ribbon/ribbon_coincident.svg',
    ConstraintOptionType.collinear => 'assets/icons/ribbon/ribbon_collinear.svg',
    ConstraintOptionType.concentric => 'assets/icons/ribbon/ribbon_concentric.svg',
    ConstraintOptionType.equalRadius => 'assets/icons/ribbon/ribbon_equal_radius.svg',
    ConstraintOptionType.tangent => 'assets/icons/ribbon/ribbon_tangent.svg',
    // P35: no dedicated ribbon glyph exists yet - reuses the same
    // dimension-tool icon `SketchDimensionBar`'s own FAB entry point
    // uses, since this button is a fast path into that exact tool (see
    // [SketchController.addRadiusDimensionFor]'s own doc comment).
    ConstraintOptionType.radius => 'assets/icons/actions/action_dimensions.svg',
    // P45: same fast-path-into-Dimension-mode rationale as radius above.
    ConstraintOptionType.diameter => 'assets/icons/actions/action_dimensions.svg',
    // Point coincident to line/curve - no dedicated glyph yet, reuses the
    // same "Coinc." icon the point-to-point row above uses, since both
    // render the same "Coinc." label and express the same underlying
    // relationship (this Point sits exactly on that geometry).
    ConstraintOptionType.pointOnLine => 'assets/icons/ribbon/ribbon_coincident.svg',
    ConstraintOptionType.pointOnCircle => 'assets/icons/ribbon/ribbon_coincident.svg',
    ConstraintOptionType.pointOnEllipse => 'assets/icons/ribbon/ribbon_coincident.svg',
    // Reuses the same padlock pair the sketchbar's own whole-sketch
    // fully-constrained indicator already uses (see sketch_screen.dart) -
    // one consistent "this can't move" visual language across both the
    // per-Point Fix action here and the whole-sketch status glyph there.
    ConstraintOptionType.fix => 'assets/icons/sketchbar/sketchbar_lock_full.svg',
    ConstraintOptionType.unfix => 'assets/icons/sketchbar/sketchbar_lock_partial.svg',
    ConstraintOptionType.merge => 'assets/icons/ribbon/ribbon_merge.svg',
  };
}

/// Wraps [SketchController.deleteSelected] with a confirmation step
/// whenever the delete would cascade beyond what's directly selected -
/// deleting a still-referenced Point/Line no longer just fails/disallows,
/// it cascades to whatever depends on it (see
/// [SketchController.computeDeleteCascade]), so this is where the user
/// gets told what else is about to go, with a per-session opt-out
/// ([SketchController.suppressDeleteCascadeWarning]). A no-op dialog (skips
/// straight to deleting) whenever nothing extra would be removed, or the
/// user already opted out this session.
///
/// Deletes the sketch selection after the cascade confirm - the ribbon's
/// Delete button, and (desktop input D3) the Delete key.
Future<void> confirmAndDeleteSketchSelection(BuildContext context, SketchController controller) async {
  final selection = controller.selectionSet;
  final cascade = controller.computeDeleteCascade(selection);
  final selectedLineIds =
      selection.where((s) => s.kind == SelectionKind.line).map((s) => s.id).toSet();
  final selectedCircleIds =
      selection.where((s) => s.kind == SelectionKind.circle).map((s) => s.id).toSet();
  final selectedArcIds = selection.where((s) => s.kind == SelectionKind.arc).map((s) => s.id).toSet();
  final selectedEllipseIds =
      selection.where((s) => s.kind == SelectionKind.ellipse).map((s) => s.id).toSet();
  final selectedSplineIds =
      selection.where((s) => s.kind == SelectionKind.spline).map((s) => s.id).toSet();
  final selectedTextIds =
      selection.where((s) => s.kind == SelectionKind.text).map((s) => s.id).toSet();
  final selectedConstraintIds =
      selection.where((s) => s.kind == SelectionKind.constraint).map((s) => s.id).toSet();
  final extraLines = cascade.lines.difference(selectedLineIds).length;
  final extraCircles = cascade.circles.difference(selectedCircleIds).length;
  final extraArcs = cascade.arcs.difference(selectedArcIds).length;
  final extraEllipses = cascade.ellipses.difference(selectedEllipseIds).length;
  final extraSplines = cascade.splines.difference(selectedSplineIds).length;
  final extraTexts = cascade.texts.difference(selectedTextIds).length;
  final extraConstraints = cascade.constraints.difference(selectedConstraintIds).length;
  final hasExtras = extraLines > 0 ||
      extraCircles > 0 ||
      extraArcs > 0 ||
      extraEllipses > 0 ||
      extraSplines > 0 ||
      extraTexts > 0 ||
      extraConstraints > 0;

  if (hasExtras && !controller.suppressDeleteCascadeWarning) {
    final parts = [
      if (extraLines > 0) '$extraLines line${extraLines == 1 ? '' : 's'}',
      if (extraCircles > 0) '$extraCircles circle${extraCircles == 1 ? '' : 's'}',
      if (extraArcs > 0) '$extraArcs arc${extraArcs == 1 ? '' : 's'}',
      if (extraEllipses > 0) '$extraEllipses ellipse${extraEllipses == 1 ? '' : 's'}',
      if (extraSplines > 0) '$extraSplines spline${extraSplines == 1 ? '' : 's'}',
      if (extraTexts > 0) '$extraTexts text${extraTexts == 1 ? '' : 's'}',
      if (extraConstraints > 0) '$extraConstraints constraint${extraConstraints == 1 ? '' : 's'}',
    ];
    var dontWarnAgain = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Delete dependent geometry?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('This also deletes ${parts.join(', ')}, since they depend on what you selected.'),
              const SizedBox(height: 8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                dense: true,
                title: const Text("Don't warn me again this session"),
                value: dontWarnAgain,
                onChanged: (value) => setDialogState(() => dontWarnAgain = value ?? false),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: const Text('Cancel')),
            FilledButton(
              onPressed: () {
                if (dontWarnAgain) controller.suppressDeleteCascadeWarning = true;
                Navigator.of(dialogContext).pop(true);
              },
              child: const Text('Delete'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true) return;
  }
  await controller.deleteSelected();
}

/// Stage 19b item 6: prompts for a new length for the given Line, pre-filled
/// with its current length (2dp), then calls
/// [SketchController.setLineLength] - mirrors how the canvas's ghost-value
/// editor commits a typed dimension, but reachable directly from the ribbon
/// instead of requiring Dimension mode.
Future<void> _showSetLengthDialog(
  BuildContext context,
  SketchController controller,
  String lineId,
) async {
  final currentLength = controller.lineLength(lineId);
  final text = currentLength == null ? '' : currentLength.toStringAsFixed(2);
  // On-device feedback ("the text box for length dimension isn't
  // pre-selected... it should be highlighted so user can type over it
  // directly"): pre-selects the whole value rather than just prefilling it
  // with the cursor at the end - same fix as `_ConstraintValueEditor` and
  // `sketch_canvas.dart`'s `GhostValueEditor`.
  final textController = TextEditingController(text: text)
    ..selection = TextSelection(baseOffset: 0, extentOffset: text.length);
  final value = await showDialog<double>(
    context: context,
    builder: (context) => _SetLengthDialog(textController: textController),
  );
  textController.dispose();
  // Stage 20 item 3: this is a freestanding function (not a State method),
  // so it has no `mounted` getter of its own - guard with `context.mounted`
  // before any further use of context-derived state, in case the ribbon
  // (and this function's caller) was torn down while the dialog was open.
  if (!context.mounted) return;
  if (value != null) {
    controller.setLineLength(lineId, value);
  }
}

class _SetLengthDialog extends StatefulWidget {
  final TextEditingController textController;

  const _SetLengthDialog({required this.textController});

  @override
  State<_SetLengthDialog> createState() => _SetLengthDialogState();
}

class _SetLengthDialogState extends State<_SetLengthDialog> {
  String? _error;
  final FocusNode _focusNode = FocusNode();

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  void _submit() {
    final value = double.tryParse(widget.textController.text);
    if (value == null || value <= 0) {
      setState(() => _error = 'Enter a positive number');
      return;
    }
    _dismiss(value);
  }

  void _cancel() => _dismiss(null);

  // Stage 23a's fix (unfocus() immediately before pop()) still reproduced
  // the `_dependents.isEmpty` crash on a real device: unfocus() only
  // *schedules* the focus change - FocusManager applies it during the next
  // frame's pre-build phase, so popping the route synchronously in the same
  // frame can still tear down the focused TextField's Element subtree before
  // that application runs. Deferring the actual pop to a post-frame callback
  // guarantees a full frame (and the focus-change application within it)
  // elapses first.
  void _dismiss(double? value) {
    _focusNode.unfocus();
    final navigator = Navigator.of(context);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (navigator.mounted) navigator.pop(value);
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Set Length'),
      content: TextField(
        controller: widget.textController,
        focusNode: _focusNode,
        autofocus: true,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: InputDecoration(
          suffixText: 'mm',
          errorText: _error,
          border: const OutlineInputBorder(),
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: _cancel,
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Set'),
        ),
      ],
    );
  }
}

/// Sketcher-roadmap Phase 9 v1 (Offset Entities): prompts for a signed
/// offset distance, then dispatches to [SketchController.offsetLine]/
/// [offsetCircle]/[offsetArc] depending on [entity]'s own kind - mirrors
/// [_showSetLengthDialog]'s "read, edit, commit" shape, but with no
/// current-value pre-fill (there is no single "current offset" a fresh
/// copy has) and a different validity rule (only exactly zero is
/// rejected - negative is meaningful, see each of those methods' own sign
/// convention doc comments).
///
/// Public (not `_`-prefixed) so it stays available from other files if
/// needed. On-device feedback round 2 ("in the offset tool, a ghost
/// preview should be shown... the screen layout will need to change so
/// the user can actually see the preview"): [SketchMode.offset]'s own
/// cursor-driven pick no longer reuses this modal dialog - a modal
/// barrier can't show a live ghost preview underneath it. It now goes
/// through a non-modal fly-up bar instead (`sketch_screen.dart`'s
/// `OffsetValueBar`, driven by [SketchController.offsetPreviewTargets]/
/// [SketchController.confirmOffsetPreview]). Only the ribbon's own
/// single-selection "Offset" chip (below) still uses this.
Future<void> showOffsetDialogFor(
  BuildContext context,
  SketchController controller,
  SketchSelection entity,
) async {
  final textController = TextEditingController();
  final value = await showDialog<double>(
    context: context,
    builder: (context) => _OffsetDialog(textController: textController),
  );
  textController.dispose();
  if (!context.mounted) return;
  if (value == null) return;
  switch (entity.kind) {
    case SelectionKind.line:
      unawaited(controller.offsetLine(entity.id, value));
    case SelectionKind.circle:
      unawaited(controller.offsetCircle(entity.id, value));
    case SelectionKind.arc:
      unawaited(controller.offsetArc(entity.id, value));
    default:
      break;
  }
}

class _OffsetDialog extends StatefulWidget {
  final TextEditingController textController;

  const _OffsetDialog({required this.textController});

  @override
  State<_OffsetDialog> createState() => _OffsetDialogState();
}

class _OffsetDialogState extends State<_OffsetDialog> {
  String? _error;
  final FocusNode _focusNode = FocusNode();

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  void _submit() {
    final value = double.tryParse(widget.textController.text);
    if (value == null || value == 0) {
      setState(() => _error = 'Enter a non-zero number');
      return;
    }
    _dismiss(value);
  }

  void _cancel() => _dismiss(null);

  // Same post-frame-callback deferral as _SetLengthDialogState._dismiss -
  // see that method's own comment for why.
  void _dismiss(double? value) {
    _focusNode.unfocus();
    final navigator = Navigator.of(context);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (navigator.mounted) navigator.pop(value);
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Offset'),
      content: TextField(
        controller: widget.textController,
        focusNode: _focusNode,
        autofocus: true,
        keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
        decoration: InputDecoration(
          suffixText: 'mm',
          helperText: 'Positive/negative picks which side',
          errorText: _error,
          border: const OutlineInputBorder(),
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: _cancel,
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Offset'),
        ),
      ],
    );
  }
}

/// The panel's top row: a bold heading plus an explicit close button - an
/// always-available way to dismiss the ribbon, alongside tapping blank
/// idle canvas space (see [SketchController.handleCanvasTap]).
class _RibbonHeader extends StatelessWidget {
  final String text;
  final VoidCallback onClose;

  const _RibbonHeader({required this.text, required this.onClose});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 4, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(text, style: const TextStyle(fontWeight: FontWeight.bold)),
          ),
          IconButton(
            tooltip: 'Close',
            icon: SvgPicture.asset(
              'assets/icons/ribbon/ribbon_close.svg',
              width: 26,
              height: 26,
              colorFilter: ColorFilter.mode(
                Theme.of(context).colorScheme.onSurface,
                BlendMode.srcIn,
              ),
            ),
            onPressed: onClose,
          ),
        ],
      ),
    );
  }
}

/// Stage 23h: lists every entity currently in [SketchController.selectionSet]
/// by its session-only auto-name (see [SketchController.selectionLabel]),
/// each with a × that deselects just that one entity (via
/// [SketchController.deselect]) without touching the rest - shown above the
/// usual chip row whenever 2+ entities are selected (see
/// [SketchRibbon._body]). Capped to a scrollable height rather than growing
/// the panel unboundedly for a very large marquee selection.
class _SelectedEntitiesList extends StatelessWidget {
  final SketchController controller;

  const _SelectedEntitiesList({required this.controller});

  @override
  Widget build(BuildContext context) {
    final selectionSet = controller.selectionSet;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 160),
      child: ListView.builder(
        shrinkWrap: true,
        padding: EdgeInsets.zero,
        itemCount: selectionSet.length,
        itemBuilder: (context, index) {
          final selection = selectionSet[index];
          return ListTile(
            dense: true,
            visualDensity: VisualDensity.compact,
            contentPadding: const EdgeInsets.only(left: 16, right: 4),
            title: Text(controller.selectionLabel(selection)),
            trailing: IconButton(
              icon: SvgPicture.asset(
                'assets/icons/ribbon/ribbon_close.svg',
                width: 24,
                height: 24,
                colorFilter: ColorFilter.mode(
                  Theme.of(context).colorScheme.onSurface,
                  BlendMode.srcIn,
                ),
              ),
              tooltip: 'Remove from selection',
              onPressed: controller.busy ? null : () => controller.deselect(selection),
            ),
          );
        },
      ),
    );
  }
}

/// One action button in the flyout's horizontally-scrolling action row -
/// an icon over a small label, greyed out (and non-tappable) when [onTap]
/// is null, which is how unwired [ConstraintOption]s and blocked actions
/// (e.g. Delete on a still-referenced Point) render per Stage 13 item 6.
class _RibbonActionChip extends StatelessWidget {
  final String svgAsset;
  final String label;
  final VoidCallback? onTap;
  final String? tooltip;

  const _RibbonActionChip({
    required this.svgAsset,
    required this.label,
    required this.onTap,
    this.tooltip,
  });

  @override
  Widget build(BuildContext context) {
    final disabled = onTap == null;
    final color = disabled ? Colors.grey : Theme.of(context).colorScheme.onSurface;
    final column = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          // A plain hover/long-press tooltip naming the action - distinct
          // from this widget's own [tooltip] field (a *blocked-reason*
          // explanation, shown only for Delete on a still-referenced
          // Point/Line, wrapping the whole column below) - both can be
          // active at once with no conflict, since Flutter tooltips nest
          // fine and only the innermost one reacts to hovering the icon
          // itself. Also gives tests a stable, label-based way to find
          // this button now that the glyph itself is an opaque SVG asset,
          // not a named IconData.
          tooltip: label,
          icon: SvgPicture.asset(
            svgAsset,
            width: 30,
            height: 30,
            colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
          ),
          onPressed: onTap,
        ),
        Text(label, style: TextStyle(fontSize: 11, color: color)),
      ],
    );
    if (tooltip == null) return column;
    return Tooltip(message: tooltip!, child: column);
  }
}

/// New work package item 3's "change value" editor: shown above the chip
/// row whenever exactly one value-bearing Constraint (Distance or Angle) is
/// selected. Mirrors the canvas's ghost-dimension value editor, but PATCHes
/// an existing constraint via [SketchController.updateSelectedConstraintValue]
/// instead of creating a new one.
class _ConstraintValueEditor extends StatefulWidget {
  final SketchController controller;

  const _ConstraintValueEditor({required this.controller});

  @override
  State<_ConstraintValueEditor> createState() => _ConstraintValueEditorState();
}

class _ConstraintValueEditorState extends State<_ConstraintValueEditor> {
  late final TextEditingController _textController;

  /// On-device feedback: a circle's radius/diameter dimension always stores the *radius* value (see [SketchController.confirmGhostValue]'s
  /// `distanceValue`), so editing it while [SketchController.showsDiameterFor] is true must show/accept the *diameter* the label itself displays, not the
  /// raw stored radius the user never sees. Parity follow-ups F4 / C4: an ellipse axis stores the semi-axis, so while it reads as the full axis the editor
  /// shows and accepts the full axis ("show full, edit 80" stores 40). Both are one factor, [SketchController.displayFactorFor] (2 or 1): the editor
  /// shows `stored * factor` and stores `typed / factor`. Tracked here (rather than read fresh in [_submit]) so [didUpdateWidget] can tell whether the
  /// toggle flipped mid-edit and re-sync the displayed text to match.
  double _factor = 1.0;

  double _computeFactor() {
    final id = widget.controller.selectedRadiusDiameterConstraintId ?? widget.controller.selectedEllipseAxisConstraintId;
    return id == null ? 1.0 : widget.controller.displayFactorFor(id);
  }

  double? _displayValue() {
    final raw = widget.controller.selectedConstraintValue;
    if (raw == null) return null;
    return raw * _factor;
  }

  @override
  void initState() {
    super.initState();
    _factor = _computeFactor();
    // On-device feedback ("the current dimension should be highlighted so
    // the user can immediately type over it"): pre-selects the whole value
    // rather than just prefilling it with the cursor at the end - same fix
    // as `sketch_canvas.dart`'s `GhostValueEditor`.
    final text = _formatValue(_displayValue());
    _textController = TextEditingController(text: text)
      ..selection = TextSelection(baseOffset: 0, extentOffset: text.length);
  }

  @override
  void didUpdateWidget(covariant _ConstraintValueEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nowFactor = _computeFactor();
    if (nowFactor != _factor) {
      _factor = nowFactor;
      final text = _formatValue(_displayValue());
      _textController.value = TextEditingValue(
        text: text,
        selection: TextSelection(baseOffset: 0, extentOffset: text.length),
      );
    }
  }

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  String _formatValue(double? value) {
    if (value == null) return '';
    return dimensionValueText(value);
  }

  void _submit() {
    final value = double.tryParse(_textController.text);
    if (value == null) return;
    widget.controller.updateSelectedConstraintValue(value / _factor);
  }

  @override
  Widget build(BuildContext context) {
    final isRadiusDiameter = widget.controller.selectedRadiusDiameterConstraintId != null;
    final isAxis = widget.controller.selectedEllipseAxisConstraintId != null;
    final suffix = widget.controller.selectedConstraintIsAngle
        ? '°'
        : isRadiusDiameter
            ? (_factor == 2.0 ? 'mm ⌀' : 'mm R')
            : isAxis
                ? (_factor == 2.0 ? 'mm full' : 'mm semi')
                : 'mm';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _textController,
              // Signed: a leading minus flips a dimension's side ([resolveDimensionSign]); for a linked offset it moves the members across (W1).
              keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
              decoration: InputDecoration(
                isDense: true,
                suffixText: suffix,
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (_) => _submit(),
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: 'Apply',
            icon: SvgPicture.asset(
              'assets/icons/ribbon/ribbon_apply.svg',
              width: 30,
              height: 30,
              colorFilter: ColorFilter.mode(
                Theme.of(context).colorScheme.onSurface,
                BlendMode.srcIn,
              ),
            ),
            onPressed: widget.controller.busy ? null : _submit,
          ),
        ],
      ),
    );
  }
}

/// On-device feedback: "when the dimension is selected there should be a
/// toggle to switch between the two [radius and diameter]" - a circle's
/// dimension always stores the *radius* value (see [SketchController.
/// confirmGhostValue]), so this only ever changes how it's *labeled* on
/// canvas and *edited* in [_ConstraintValueEditor] (see
/// [SketchController.showsDiameterFor]'s own doc comment), never the
/// underlying constraint - a purely client-side display preference, so
/// toggling is instant with no backend round-trip.
class _RadiusDiameterToggle extends StatelessWidget {
  final SketchController controller;
  final String constraintId;

  const _RadiusDiameterToggle({required this.controller, required this.constraintId});

  @override
  Widget build(BuildContext context) {
    final showsDiameter = controller.showsDiameterFor(constraintId);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Row(
        children: [
          Expanded(
            child: ChoiceChip(
              label: const Text('Radius (R)'),
              selected: !showsDiameter,
              onSelected: (_) {
                if (showsDiameter) controller.toggleRadiusDiameterDisplay(constraintId);
              },
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: ChoiceChip(
              label: const Text('Diameter (⌀)'),
              selected: showsDiameter,
              onSelected: (_) {
                if (!showsDiameter) controller.toggleRadiusDiameterDisplay(constraintId);
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Parity follow-ups F4 / C4: the ellipse axis counterpart of [_RadiusDiameterToggle] - "Show full axis" / "Show semi-axis" on a selected ellipse axis
/// dimension. The constraint stores the semi-axis (centre to tip) either way; the choice is how it is drawn (tip to tip, or centre to tip) and what the
/// editor above shows and accepts. It is saved with the dimension's label record, so a reload and the other app show it the same way.
class _AxisToggle extends StatelessWidget {
  final SketchController controller;
  final String constraintId;

  const _AxisToggle({required this.controller, required this.constraintId});

  @override
  Widget build(BuildContext context) {
    final showsFull = controller.showsFullAxisFor(constraintId);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Row(
        children: [
          Expanded(
            child: ChoiceChip(
              label: const Text('Show semi-axis'),
              selected: !showsFull,
              onSelected: (_) {
                if (showsFull) controller.toggleAxisDisplay(constraintId);
              },
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: ChoiceChip(
              label: const Text('Show full axis'),
              selected: showsFull,
              onSelected: (_) {
                if (!showsFull) controller.toggleAxisDisplay(constraintId);
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Desktop input D3: what the Delete key does to the sketch selection - the
/// same as the ribbon's Delete chip (a pattern / mirror instance deletes
/// itself, everything else goes through [confirmAndDeleteSketchSelection]),
/// or null when the ribbon's chip would be disabled (nothing selected, busy,
/// or a lone Point that can't be deleted).
VoidCallback? sketchDeleteAction(BuildContext context, SketchController controller) {
  final selectionSet = controller.selectionSet;
  if (selectionSet.isEmpty || controller.busy) return null;
  final single = selectionSet.length == 1 ? selectionSet.first : null;
  if (single?.kind == SelectionKind.mirrorInstance) return () => controller.deleteMirrorInstanceById(single!.id);
  if (single?.kind == SelectionKind.patternInstance) return () => controller.deletePatternInstanceById(single!.id);
  if ((single?.kind == SelectionKind.point || single?.kind == SelectionKind.line) &&
      controller.selectedPointDeleteBlockedReason != null) {
    return null;
  }
  return () => confirmAndDeleteSketchSelection(context, controller);
}
