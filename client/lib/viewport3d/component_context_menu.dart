import 'package:material_ui/material_ui.dart';

import 'action_sheet.dart';

/// Assembly support Phase 3b (`docs/assembly-scope.md` §3): the actions
/// Phase 4's Component context menu will offer for a single selected
/// Occurrence - Make Focus/Exit Focus (wiring `AssemblyFocusStack.push`/
/// `pop` for the first time), Move/Rotate (Phase 5's gizmo), Hide/Show,
/// Isolate, Mate (Phase 6), and Pattern (Phase 7). Built now, alongside the
/// Assembly-lens "Add" FAB menu (`add_button_menu.dart`'s
/// [AssemblyAddMenuAction]), since both are the same flat bottom-sheet-
/// action-list shape and share two entries (Mate/Pattern) - see
/// [showComponentContextMenu]'s own doc comment for why this file exists
/// ahead of the phase that actually wires it up.
/// The one label for Edit Alone (menu entry, selection drawer button, pill, ribbon).
const String kEditAloneLabel = 'Edit Alone';

/// The one label for Rename file... (the row menu and the root row's menu).
const String kRenameFileLabel = 'Rename file...';

/// Why Move/Rotate and Pattern are off for a nested row (A4).
const String kNestedComponentReason = 'Focus the sub-assembly first';

/// Origin O4 (`docs/origin-scope.md` section 8): Mate to origin's label and why it is off.
const String kMateToOriginLabel = 'Mate to origin';
const String kGroundedMateToOriginReason = 'Grounded: Float it first';
const String kPatternCopyMateToOriginReason = 'A pattern copy follows its source: mate the source';

/// D4 / D5 labels (#18, #16).
const String kMoveToFolderLabel = 'Move to folder...';
const String kNewFolderLabel = 'New folder';
const String kMoveToLabel = 'Move to...';
const String kMoveInTreeLabel = 'Move in tree...';

/// D4 / D5: the second menu of [ComponentContextMenuAction.moveInTree]: Move up and Move down (a reorder in the level), Move to... (another
/// assembly level) and Move to folder.... [showMoves] false leaves the three moves out (a backend that cannot move); [moveRefusal] greys them
/// with its reason; Move up / Move down are greyed with [upRefusal] / [downRefusal] (first or last in its level, folder or group).
Future<ComponentContextMenuAction?> showMoveMenu(
  BuildContext context, {
  Offset? at,
  required bool showMoveToFolder,
  required bool showMoves,
  String? upRefusal,
  String? downRefusal,
  String? moveRefusal,
}) =>
    showContextMenu<ComponentContextMenuAction>(context, at: at, [
      if (showMoves) ...[
        ActionSheetEntry(
          action: ComponentContextMenuAction.moveUp,
          label: 'Move up',
          icon: Icons.arrow_upward,
          enabled: moveRefusal == null && upRefusal == null,
          disabledReason: moveRefusal ?? upRefusal,
        ),
        ActionSheetEntry(
          action: ComponentContextMenuAction.moveDown,
          label: 'Move down',
          icon: Icons.arrow_downward,
          enabled: moveRefusal == null && downRefusal == null,
          disabledReason: moveRefusal ?? downRefusal,
        ),
        ActionSheetEntry(
          action: ComponentContextMenuAction.moveTo,
          label: kMoveToLabel,
          icon: Icons.low_priority,
          enabled: moveRefusal == null,
          disabledReason: moveRefusal,
        ),
      ],
      if (showMoveToFolder)
        ActionSheetEntry(
          action: ComponentContextMenuAction.moveToFolder,
          label: kMoveToFolderLabel,
          icon: Icons.drive_file_move_rtl_outlined,
          dividerBefore: showMoves,
        ),
    ]);

/// D4: a user folder row's menu (long press, right click, the phone bar's More): Rename and Delete.
Future<ComponentContextMenuAction?> showFolderRowMenu(BuildContext context, {Offset? at}) =>
    showContextMenu<ComponentContextMenuAction>(context, at: at, const [
      ActionSheetEntry(action: ComponentContextMenuAction.renameFolder, label: 'Rename', icon: Icons.drive_file_rename_outline),
      ActionSheetEntry(action: ComponentContextMenuAction.deleteFolder, label: 'Delete', icon: Icons.folder_delete_outlined),
    ]);

enum ComponentContextMenuAction {
  /// Edit Alone: edit this component or sub-assembly on its own, inside the same screen (`kEditAloneLabel`).
  editAlone,
  makeFocus,
  exitFocus,
  zoomToSelection,

  /// B2: opens the tree down to the selected row (a row picked in 3D can sit in a collapsed branch) and scrolls to it.
  expandToSelection,

  /// C2 (#7): the component's mates on its parent level, to pick one (it is selected and its row revealed).
  mates,
  moveRotate,
  hide,
  show,
  isolate,
  mate,

  /// Origin O4 (`docs/origin-scope.md` section 8, D1): three coincident mates between the component's Origin planes and the assembly's.
  mateToOrigin,
  pattern,
  fix,
  float,
  rename,

  /// D7 (#20): renames the Part's file (and the document's own, on the root row); see `part_screen.dart` `_renameFile`.
  renameFile,
  appearance,
  delete,

  /// D4 / D5: opens [showMoveMenu] (the entries below it).
  moveInTree,

  /// D4 (#18): put the component in a user folder of its level, a new one, or none.
  moveToFolder,

  /// D4: a new, empty user folder in this assembly's level (an assembly row, the root row).
  newFolder,

  /// D4: a user folder row's own actions.
  renameFolder,
  deleteFolder,

  /// D5 (#16): reorder within the level, or move into another assembly level (the phone's way; the desktop drags too).
  moveUp,
  moveDown,
  moveTo,
}

/// Desktop input D4: [at] (a mouse right click's global position) shows
/// it as a popup there instead of the bottom sheet.
///
/// Shows the Component context menu for one Occurrence -
/// `AssemblyTreePanel.onOccurrenceLongPress`'s eventual real action (Phase
/// 4; today that callback only selects the row - see its own doc comment
/// in `part_screen.dart`). Not wired to that call site yet: Make Focus/
/// Exit Focus need `SelectionFilterState`'s new `component` kind and the
/// opacity/selectability split Phase 4 builds first (`docs/assembly-
/// scope.md` §3), so this function exists and is directly tested on its
/// own, but has no caller in `part_screen.dart` until that phase lands -
/// the same "build the shared shell now, wire the call site later" split
/// this phase applies to [AssemblyAddMenuAction] above.
///
/// [isFocused] picks Make Focus vs Exit Focus (a Part already focused
/// shows "Exit Focus" instead, mirroring `AssemblyFocusStack.isFocused`);
/// [hidden] picks Hide vs Show, the same "label names the next state"
/// convention `PartToolbar`'s own Hide/Show Reference Planes entry uses.
/// Pattern is enabled too (Phase 7, `docs/assembly-scope.md` §2j) - its own
/// handler opens `PatternPanel` targeting whichever Occurrence was
/// long-pressed as the pattern's own (single) source, mirroring how Mate's
/// entry opens its own authoring flow.
/// Move/Rotate is enabled - found disabled during a post-Phase-5
/// completeness audit (`docs/assembly-scope.md` appendix item 5) even
/// though Phase 5's gizmo already works via plain tap-selection, entirely
/// independent of this menu entry: `part_screen.dart`'s
/// `_onOccurrenceLongPress` already selects the long-pressed row (setting
/// `_selectedOccurrenceId`, exactly what `_gizmoTargetOccurrence` reads)
/// before this menu even opens, so enabling the entry needed no new
/// handling of its own. Mate is enabled too (Phase 6's mate solver) - its
/// own handler opens the same generic 2-entity picking flow the "Add"
/// FAB's own Add Mate entry does.
Future<ComponentContextMenuAction?> showComponentContextMenu(
  BuildContext context, {
  required bool isFocused,
  required bool hidden,
  required bool fixed,
  Offset? at,
  // False inside Edit Alone: it would be the same as Make Focus there.
  bool showEditAlone = true,
  // A4: the row is nested below the assembly being edited. Move/Rotate and Pattern work on the components directly in it.
  bool nested = false,
  // B2: Expand to selection only where the assembly tree can be shown (the Assembly lens, no tool panel or hidden chrome keeping it out).
  bool showExpandToSelection = true,
  // C2: the component's mates on its parent level: 0 leaves the entry out, null shows it while they are being read.
  int? mateCount = 0,
  // D7: Rename file... on a placed Part that has a file in the project (not a missing one, not one never written).
  bool canRenameFile = false,
  // D4 / D5: Move in tree... (its second menu, [showMoveMenu], holds Move to folder... and the moves) when either applies; New folder on an
  // assembly row.
  bool showMoveToFolder = false,
  bool showNewFolder = false,
  bool showMoves = false,
  // Origin O4: the row is a component pattern's copy (Mate to origin is off: the copy follows its source).
  bool patternCopy = false,
  // Origin O4: false leaves Mate to origin out (a backend without `origin.mates`).
  bool showMateToOrigin = true,
}) {
  return showContextMenu<ComponentContextMenuAction>(context, at: at, [
    if (showEditAlone)
      const ActionSheetEntry(
        action: ComponentContextMenuAction.editAlone,
        label: kEditAloneLabel,
        icon: Icons.edit_note,
      ),
    ActionSheetEntry(
      action: isFocused ? ComponentContextMenuAction.exitFocus : ComponentContextMenuAction.makeFocus,
      label: isFocused ? 'Exit Focus' : 'Make Focus',
      icon: isFocused ? Icons.output_outlined : Icons.center_focus_strong_outlined,
    ),
    // A4.1: frames the camera on this row's parts (a sub-assembly: everything in it).
    const ActionSheetEntry(
      action: ComponentContextMenuAction.zoomToSelection,
      label: 'Zoom to selection',
      icon: Icons.zoom_out_map,
      shortcut: 'Shift+F',
    ),
    if (showExpandToSelection)
      const ActionSheetEntry(
        action: ComponentContextMenuAction.expandToSelection,
        label: 'Expand to selection',
        icon: Icons.my_location,
      ),
    if (mateCount != 0)
      ActionSheetEntry(
        action: ComponentContextMenuAction.mates,
        label: mateCount == null ? 'Mates...' : 'Mates ($mateCount)...',
        icon: Icons.link,
      ),
    ActionSheetEntry(
      action: ComponentContextMenuAction.moveRotate,
      label: 'Move/Rotate',
      icon: Icons.open_with,
      // A `fixed` Occurrence's own gizmo never shows (`_gizmoTargetOccurrence`'s
      // own doc comment) and the backend rejects a transform PATCH against
      // one outright (`occurrence_is_fixed`) - disabling this entry up front
      // avoids offering an action that would silently do nothing (no gizmo
      // ever appears) or surface a raw server error either way.
      enabled: !fixed && !nested,
      disabledReason: nested ? kNestedComponentReason : (fixed ? 'Float this component first' : null),
    ),
    ActionSheetEntry(
      action: hidden ? ComponentContextMenuAction.show : ComponentContextMenuAction.hide,
      label: hidden ? 'Show' : 'Hide',
      icon: hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined,
    ),
    const ActionSheetEntry(
      action: ComponentContextMenuAction.isolate,
      label: 'Isolate',
      icon: Icons.filter_center_focus,
    ),
    // Bug report (assembly testing): "I can't find a method of applying a
    // fix on a part" - a "Fix" constraint (mirrors real CAD's own fixed/
    // grounded-component convention), same "label names the next state"
    // convention Hide/Show above already uses. Backed by `Occurrence.fixed`
    // (`update_occurrence_transform`'s own `fixed` field) - locks this
    // Occurrence's transform against the gizmo and any Mate solve
    // targeting it (see that endpoint's own `occurrence_is_fixed` 422).
    ActionSheetEntry(
      action: fixed ? ComponentContextMenuAction.float : ComponentContextMenuAction.fix,
      label: fixed ? 'Float' : 'Fix',
      icon: fixed ? Icons.push_pin : Icons.push_pin_outlined,
    ),
    const ActionSheetEntry(
      action: ComponentContextMenuAction.mate,
      label: 'Mate',
      icon: Icons.link,
    ),
    // Origin O4 (D1): fully defines the component at the assembly origin. A grounded one is already placed (the first component is
    // grounded, never auto-mated), and a nested one or a pattern copy is mated on its own level or through its source.
    if (showMateToOrigin)
      ActionSheetEntry(
        action: ComponentContextMenuAction.mateToOrigin,
        label: kMateToOriginLabel,
        icon: Icons.my_location_outlined,
        enabled: !fixed && !nested && !patternCopy,
        disabledReason: nested
            ? kNestedComponentReason
            : patternCopy
                ? kPatternCopyMateToOriginReason
                : (fixed ? kGroundedMateToOriginReason : null),
      ),
    ActionSheetEntry(
      action: ComponentContextMenuAction.pattern,
      label: 'Pattern',
      icon: Icons.grid_view_outlined,
      enabled: !nested,
      disabledReason: nested ? kNestedComponentReason : null,
    ),
    // Save/project overhaul Phase 2 (`docs/save-project-overhaul-scope.md`
    // §3.2): the correction path for Create Component's own auto-generated
    // "Component N" default - `part_screen.dart`'s own handler renames the
    // Occurrence's display name always, and (when this Part is only
    // instanced once in the current session) the underlying Part's own
    // name and on-disk file too.
    const ActionSheetEntry(
      action: ComponentContextMenuAction.rename,
      label: 'Rename',
      icon: Icons.drive_file_rename_outline,
    ),
    // D7 (#20): the file's own name, apart from the label above.
    if (canRenameFile)
      const ActionSheetEntry(
        action: ComponentContextMenuAction.renameFile,
        label: kRenameFileLabel,
        icon: Icons.drive_file_move_outline,
      ),
    // D4 / D5: Move to folder..., Move up, Move down and Move to... behind one entry (the menu is long already; [showMoveMenu] lists them).
    if (showMoveToFolder || showMoves)
      const ActionSheetEntry(
        action: ComponentContextMenuAction.moveInTree,
        label: kMoveInTreeLabel,
        icon: Icons.low_priority,
      ),
    if (showNewFolder)
      const ActionSheetEntry(
        action: ComponentContextMenuAction.newFolder,
        label: kNewFolderLabel,
        icon: Icons.create_new_folder_outlined,
      ),
    // The Appearance tool (`docs/appearance-tool-scope.md` V3): opens the Appearance panel on this component.
    const ActionSheetEntry(
      action: ComponentContextMenuAction.appearance,
      label: 'Appearance...',
      icon: Icons.palette_outlined,
    ),
    // Assembly-audit gap `[27]` (`docs/assembly-scope.md`): no way to remove
    // a placed component from an assembly had ever been built - full CRUD
    // existed for Mates/ComponentPatterns but only ever PATCH for an
    // Occurrence itself. `part_screen.dart`'s own handler warns first
    // (naming any Mate/ComponentPattern that would cascade-delete along
    // with it) before actually calling `DocumentApiClient.deleteOccurrence`.
    const ActionSheetEntry(
      action: ComponentContextMenuAction.delete,
      label: 'Delete',
      icon: Icons.delete_outline,
    ),
  ]);
}
