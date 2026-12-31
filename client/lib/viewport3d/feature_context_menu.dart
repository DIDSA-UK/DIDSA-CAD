import 'package:material_ui/material_ui.dart';

import 'action_sheet.dart';
import 'svg_icon.dart';

/// Actions available from a Feature's long-press context menu. Stage 8 adds
/// [toggleVisibility] above the existing [delete]; Stage 9 adds [extrude]
/// above both; Prompt F adds [revolve] alongside [extrude]; Sweep adds
/// [sweep] alongside both; the sketcher-roadmap feedback round adds
/// [redefineOrientation]; Pattern/Mirror scoping's Phase 6 adds [pattern]
/// (on-device feedback: "user should now be able to start pattern from
/// long press a feature in the tree") - later stages can add further
/// entries here without changing how the menu itself is shown or wired up.
///
/// Pattern/Mirror scoping's Phase 9 (`docs/pattern-mirror-scope.md`
/// §2.12/§4) adds [mirror] (the entry-point asymmetry this phase fixes:
/// [pattern] already had this "seed from this Feature via
/// `source_feature_ids`" entry, Mirror never did) and folds Phase 8's
/// separate [patternIntoTarget]/[mirrorIntoTarget] entries back into
/// [pattern]/[mirror] themselves - a Feature eligible for the
/// `tool_feature_id` seed mode (see `PartScreen._isEligibleToolFeature`)
/// now shows the same single "Pattern"/"Mirror" entry as any other
/// body-producing Feature, with the choice of which of the two mutually-
/// exclusive seed fields to use surfaced as a toggle *inside* the opened
/// panel instead (`PatternPanel.seedKind`/`MirrorPanel.seedKind`) - see
/// [showPattern]'s own doc comment for the widened gate this implies.
/// Boolean family, first entry (Merge): [merge] mirrors [pattern]/[mirror]'s
/// own "seed from this Feature" entry exactly - shown for any Feature that
/// mints a Body of its own (see [showMerge]'s own doc comment). Boolean
/// family, Subtract/Common: [subtract]/[common] mirror [merge] the same way,
/// each seeding the long-pressed Feature's own Body/Bodies as the *targets*
/// of a new guided Subtract/Common session (see [showSubtract]/[showCommon]'s
/// own doc comment). Boolean family, fourth/last entry: [split] mirrors
/// [merge]/[subtract]/[common] the same way, seeding the long-pressed
/// Feature's own Body as the guided Split flow's single required target
/// (see [showSplit]'s own doc comment).
///
/// Bug fix: [surface] gives Extrude Surface the same long-press-on-Sketch
/// route Extrude/Revolve/Sweep already have - previously the only way to
/// create one was Add > Feature > Surfacing, with no shortcut from the tree
/// itself (see [showSurface]'s own doc comment).
enum FeatureContextMenuAction {
  /// Tree P2: opens the feature's edit panel (rolled back to it). The tree's tap now selects; Edit is here, in the selection bar and on a
  /// double-tap / double-click.
  edit,

  /// D6 (#17): puts the rollback bar just below this feature (the part is built up to it). Offered when the bar can move ([showRollBack]).
  rollBackToHere,
  extrude,
  revolve,
  sweep,
  wrap,
  fabrication,

  /// A closed sketch kept as a section, for members of fabrications.
  useAsSection,
  surface,
  redefineOrientation,
  pattern,
  mirror,
  merge,
  subtract,
  common,
  split,
  toggleVisibility,

  /// Tree P2: level-of-detail "pin to coarse" (the old row's pin control). Offered only for a coarse-eligible feature ([coarsePinned] non-null).
  toggleCoarsePin,
  delete,
}

/// Shows a bottom sheet of actions for a single Feature, opened by a
/// long-press on its row in the tree. A bottom sheet - rather than wiring
/// long-press directly to a single action - is what lets later stages add
/// more entries alongside Delete without restructuring this call site or
/// the old build tree panel.
///
/// [isHidden] selects the Hide/Show label and icon for the toggle-visibility
/// entry, reflecting that Feature's current state in [PartScreen].
///
/// [showExtrude] gates the Extrude entry's presence entirely - only a
/// SketchFeature can be extruded, so an ExtrudeFeature row passes `false`
/// and gets no entry at all. When shown, [canExtrude] (the closed-profile
/// check the caller already ran when the menu was opened, not on every
/// render) determines whether it's enabled; when disabled,
/// [extrudeDisabledReason] is shown as its subtitle.
///
/// Prompt F: [showRevolve]/[canRevolve]/[revolveDisabledReason] mirror
/// [showExtrude]/[canExtrude]/[extrudeDisabledReason] exactly - same
/// closed-profile eligibility, same "only a SketchFeature gets this entry"
/// gate. [showSweep]/[canSweep]/[sweepDisabledReason] mirror both the same
/// way.
///
/// [showRedefineOrientation] gates the "Sketch Orientation" entry - only a
/// SketchFeature offers it (same "only a SketchFeature" gate as Extrude/
/// Revolve/Sweep), always enabled when shown (no eligibility check, unlike
/// those three). Sketcher-roadmap feedback round: this is now the sole way
/// to redefine an existing Sketch's orientation - the old 2D-only
/// hamburger-menu sheet gave the user no 3D reference to judge flip/rotate
/// against, so it's gone; this reuses the same 3D-viewport orientation
/// confirm step a brand new Sketch already shows.
///
/// Bug fix: [showSurface] gates the "Extrude Surface" entry - only a
/// SketchFeature offers it (same "only a SketchFeature" gate as Extrude/
/// Revolve/Sweep), but unlike those three it's always enabled when shown -
/// a Surface has no closed-profile eligibility restriction at all (it
/// accepts even a single open wire, see the backend `SurfaceFeature`'s own
/// docstring), so this mirrors [showPattern]/[showMirror]'s simpler
/// always-enabled shape, not [showExtrude]'s canX/disabledReason one.
///
/// Pattern/Mirror scoping's Phase 6: [showPattern] gates the "Pattern"
/// entry - shown for any Feature that mints a Body of its own (Extrude/
/// Revolve/Sweep/Import/Mirror/Pattern, mirrors `PartScreen`'s own
/// `_bodyProducingFeatureTypes`), always enabled when shown (no
/// eligibility check needed - `source_feature_ids` resolves against
/// whatever the Feature currently produces, at solve time, same as every
/// other Feature-tree-as-selection-source use).
///
/// Pattern/Mirror scoping's Phase 9 (`docs/pattern-mirror-scope.md`
/// §2.12/§4): [showPattern]'s own gate widened to the *union* of
/// `_bodyProducingFeatureTypes` and the backend's own
/// `invalid_tool_feature_ref` eligibility check (`PartScreen.
/// _isEligibleToolFeature` - an Extrude/Revolve/Sweep in Cut mode, or Boss
/// mode with a non-empty `target_body_ids`) - folding Phase 8's separate
/// "Pattern into Target"/"Mirror into Target" entries back into this one
/// (see [FeatureContextMenuAction]'s own doc comment). [showMirror] mirrors
/// [showPattern] exactly - the entry-point asymmetry this phase fixes (see
/// [FeatureContextMenuAction.mirror]'s own doc comment). Both stay always-
/// enabled-when-shown, same reasoning as before.
/// Boolean family, first entry: [showMerge] gates the "Merge" entry -
/// mirrors [showPattern]/[showMirror]'s own gate exactly (any Feature that
/// mints a Body of its own - `PartScreen._bodyProducingFeatureTypes`), no
/// `tool_feature_id`-style widening (Merge has no such mode). Always
/// enabled when shown, same reasoning as [showPattern]/[showMirror].
/// Boolean family, Subtract/Common: [showSubtract]/[showCommon] mirror
/// [showMerge]'s own gate exactly - same reasoning, same always-enabled-
/// when-shown shape. Boolean family, fourth/last entry: [showSplit] mirrors
/// [showMerge]/[showSubtract]/[showCommon]'s own gate exactly too.
/// Desktop input D4: [at] (a mouse right click) shows it as a popup there
/// instead of the bottom sheet. Tree P2: [showEdit] puts Edit first (a feature with an edit panel); [coarsePinned] (null: not
/// coarse-eligible) adds the level-of-detail pin.
Future<FeatureContextMenuAction?> showFeatureContextMenu(
  BuildContext context, {
  required bool isHidden,
  bool showExtrude = false,
  bool canExtrude = false,
  String? extrudeDisabledReason,
  bool showRevolve = false,
  bool canRevolve = false,
  String? revolveDisabledReason,
  bool showSweep = false,
  bool canSweep = false,
  String? sweepDisabledReason,
  bool showWrap = false,
  bool canWrap = false,
  String? wrapDisabledReason,
  bool showFabrication = false,
  bool showUseAsSection = false,
  bool showRedefineOrientation = false,
  bool showSurface = false,
  bool showPattern = false,
  bool showMirror = false,
  bool showMerge = false,
  bool showSubtract = false,
  bool showCommon = false,
  bool showSplit = false,
  bool showEdit = false,
  bool showRollBack = false,
  bool? coarsePinned,
  Offset? at,
}) {
  // Desktop input D4: one entry list for both presentations - the bottom
  // sheet for touch (as before) and a popup at [at] for a mouse right click.
  // Revolve/Sweep joining Extrude means up to 5 entries (3 of them with a
  // wrapping subtitle) can appear at once; the sheet scrolls rather than
  // clipping on a short screen.
  return showContextMenu<FeatureContextMenuAction>(context, at: at, [
    if (showEdit)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.edit,
        label: 'Edit',
        icon: Icons.edit_outlined,
      ),
    if (showRollBack)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.rollBackToHere,
        label: 'Roll back to here',
        icon: Icons.history,
      ),
    if (showExtrude)
      ActionSheetEntry(
        action: FeatureContextMenuAction.extrude,
        label: 'Extrude',
        leading: const SvgIcon('assets/icons/feature/feature_extrude.svg'),
        enabled: canExtrude,
        disabledReason: extrudeDisabledReason ?? 'Not available',
      ),
    if (showRevolve)
      ActionSheetEntry(
        action: FeatureContextMenuAction.revolve,
        label: 'Revolve',
        leading: const SvgIcon('assets/icons/feature/feature_revolve.svg'),
        enabled: canRevolve,
        disabledReason: revolveDisabledReason ?? 'Not available',
      ),
    if (showSweep)
      ActionSheetEntry(
        action: FeatureContextMenuAction.sweep,
        label: 'Sweep',
        leading: const SvgIcon('assets/icons/feature/feature_sweep.svg'),
        enabled: canSweep,
        disabledReason: sweepDisabledReason ?? 'Not available',
      ),
    if (showWrap)
      ActionSheetEntry(
        action: FeatureContextMenuAction.wrap,
        label: 'Wrap',
        leading: const SvgIcon('assets/icons/feature/feature_wrap.svg'),
        enabled: canWrap,
        disabledReason: wrapDisabledReason ?? 'Not available',
      ),
    if (showFabrication)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.fabrication,
        label: 'Fabrication',
        leading: SvgIcon('assets/icons/feature/feature_fabrication.svg'),
      ),
    if (showUseAsSection)
      ActionSheetEntry(
        action: FeatureContextMenuAction.useAsSection,
        label: 'Use as a section',
        icon: Icons.bookmark_add_outlined,
        // A section needs what a wrap does: closed shapes.
        enabled: canWrap,
        disabledReason: wrapDisabledReason ?? 'Not available',
      ),
    if (showRedefineOrientation)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.redefineOrientation,
        label: 'Sketch Orientation',
        icon: Icons.rotate_90_degrees_ccw,
      ),
    if (showSurface)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.surface,
        label: 'Extrude Surface',
        leading: SvgIcon('assets/icons/feature/feature_surface.svg'),
      ),
    if (showPattern)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.pattern,
        label: 'Pattern',
        leading: SvgIcon('assets/icons/feature/feature_pattern.svg'),
      ),
    if (showMirror)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.mirror,
        label: 'Mirror',
        leading: SvgIcon('assets/icons/feature/feature_mirror.svg'),
      ),
    if (showMerge)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.merge,
        label: 'Merge',
        leading: SvgIcon('assets/icons/feature/feature_merge.svg'),
      ),
    if (showSubtract)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.subtract,
        label: 'Subtract',
        leading: SvgIcon('assets/icons/feature/feature_merge.svg'),
      ),
    if (showCommon)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.common,
        label: 'Common',
        leading: SvgIcon('assets/icons/feature/feature_merge.svg'),
      ),
    if (showSplit)
      const ActionSheetEntry(
        action: FeatureContextMenuAction.split,
        label: 'Split',
        leading: SvgIcon('assets/icons/feature/feature_split.svg'),
      ),
    ActionSheetEntry(
      action: FeatureContextMenuAction.toggleVisibility,
      label: isHidden ? 'Show' : 'Hide',
      icon: isHidden ? Icons.visibility : Icons.visibility_off,
    ),
    if (coarsePinned != null)
      ActionSheetEntry(
        action: FeatureContextMenuAction.toggleCoarsePin,
        label: coarsePinned ? 'Show full detail' : 'Always show simplified geometry',
        icon: coarsePinned ? Icons.blur_on : Icons.blur_off,
      ),
    const ActionSheetEntry(
      action: FeatureContextMenuAction.delete,
      label: 'Delete',
      icon: Icons.delete,
      iconColor: Colors.red,
    ),
  ]);
}

/// Actions available from a Body row's long-press context menu. Only
/// [toggleVisibility] exists today - a Body can't be renamed or deleted
/// directly (that's done via the Feature that produced it) - but this stays
/// an enum + bottom sheet, matching [FeatureContextMenuAction]/
/// [showFeatureContextMenu]'s own shape, so a later stage can add more
/// entries here without restructuring this call site or the old build tree panel.
enum BodyContextMenuAction { toggleVisibility, changeMember, assignMaterial }

/// On-device feedback: a Body row's long-press used to toggle Hide/Show
/// directly; this instead shows a bottom sheet in the same style as
/// [showFeatureContextMenu]. `assignMaterial` opens the material picker
/// (`material_picker_sheet.dart`) scoped to this Body - see
/// `PartScreen._onBodyLongPress`'s own dispatch.
Future<BodyContextMenuAction?> showBodyContextMenu(
  BuildContext context, {
  required bool isHidden,
  bool isMember = false,
  Offset? at,
}) {
  return showContextMenu<BodyContextMenuAction>(context, at: at, [
    if (isMember)
      const ActionSheetEntry(action: BodyContextMenuAction.changeMember, label: 'Change Member', icon: Icons.tune),
    ActionSheetEntry(
      action: BodyContextMenuAction.toggleVisibility,
      label: isHidden ? 'Show' : 'Hide',
      icon: isHidden ? Icons.visibility : Icons.visibility_off,
    ),
    const ActionSheetEntry(
      action: BodyContextMenuAction.assignMaterial,
      label: 'Assign Material',
      icon: Icons.science_outlined,
    ),
  ]);
}
