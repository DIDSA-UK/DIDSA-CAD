import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';

import 'resizable_tool_panel.dart';
import 'keyboard_shortcuts.dart';

/// One piece a Split made (W4, bug report 2026-12-16): a Body `<target>#i`, the name the tree gives it, and its volume when it could be
/// worked out from the mesh (null: not shown).
class SplitPiece {
  final String bodyId;
  final String label;

  /// Cubic millimetres, from the piece's mesh.
  final double? volume;

  const SplitPiece({required this.bodyId, required this.label, this.volume});
}

/// Boolean family, fourth/last entry: the bottom-sheet-style panel
/// [PartScreen] opens once the guided Split flow's `pickingTool` step
/// resolves a cutting Plane or Surface (see `selection_actions.dart`'s
/// `contextActionsFor` for the ambient entry's own identical single-Body
/// gate). Unlike [MergePanel]/[BooleanPanel] there is no further option to
/// pick here at all - the target Body and the tool are both already fully
/// resolved by the time this shows (`pickingTarget`/`pickingTool` each
/// auto-advance the instant their own single, unambiguous pick lands - see
/// `PartScreen`'s own "Boolean family, fourth/last entry: Split" state-field
/// section header comment) - so this is just a summary row plus
/// Cancel/Confirm, mirroring [MergePanel]'s own minimal shape exactly.
class SplitPanel extends StatelessWidget {
  /// 'Split', or 'Edit Split' while editing an already-existing
  /// SplitFeature - matches every other panel's `title` param (see
  /// `PartScreen._openSplitPanelForEdit`).
  final String title;

  final String? tooltip;

  /// `'Plane'` or `'Surface (<name>)'` - which kind of tool this Split
  /// uses, and (for a Surface) its own display name when known. Computed by
  /// [PartScreen] (it alone has the id-to-name maps this needs), not this
  /// widget - mirrors [BooleanPanel.isSubtract]'s own "caller decides which
  /// summary copy applies" split.
  final String toolSummary;

  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  /// W4: the pieces the Split made, each with a Keep check; empty until the preview Split is built (no list is shown then).
  final List<SplitPiece> pieces;

  /// The pieces whose Keep check is off: OK adds a Delete Body for each.
  final Set<String> discardedPieceIds;

  /// A Keep check changed: the piece and whether it is now kept.
  final void Function(String bodyId, bool keep)? onKeepChanged;

  /// The pointer is over a piece row (or a touch is down on it): the piece to light in the viewport; null when it leaves.
  final ValueChanged<String?>? onHoverPiece;

  /// Lines to show under the list: a Delete Body dropped because its piece is gone, the Split's own `split_no_cut` warning.
  final List<String> notices;

  const SplitPanel({
    super.key,
    this.title = 'Split',
    this.tooltip,
    required this.toolSummary,
    required this.onConfirm,
    required this.onCancel,
    this.pieces = const [],
    this.discardedPieceIds = const {},
    this.onKeepChanged,
    this.onHoverPiece,
    this.notices = const [],
  });

  static String _volumeText(double volume) {
    if (volume >= 1000000) return '${(volume / 1000000).toStringAsFixed(2)} L';
    if (volume >= 1000) return '${(volume / 1000).toStringAsFixed(1)} cm\u00b3';
    return '${volume.toStringAsFixed(0)} mm\u00b3';
  }

  Widget _pieceRow(BuildContext context, SplitPiece piece) {
    final keep = !discardedPieceIds.contains(piece.bodyId);
    return MouseRegion(
      onEnter: (_) => onHoverPiece?.call(piece.bodyId),
      onExit: (_) => onHoverPiece?.call(null),
      child: Listener(
        // A finger has no hover: it lights the piece while it is down on the row.
        onPointerDown: (e) {
          if (e.kind == PointerDeviceKind.touch) onHoverPiece?.call(piece.bodyId);
        },
        onPointerUp: (e) {
          if (e.kind == PointerDeviceKind.touch) onHoverPiece?.call(null);
        },
        onPointerCancel: (e) {
          if (e.kind == PointerDeviceKind.touch) onHoverPiece?.call(null);
        },
        child: CheckboxListTile(
          key: ValueKey('split-piece-${piece.bodyId}'),
          dense: true,
          visualDensity: VisualDensity.compact,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: keep,
          onChanged: onKeepChanged == null ? null : (value) => onKeepChanged!(piece.bodyId, value ?? true),
          title: Text(piece.label),
          subtitle: Text(
            [
              if (piece.volume != null) _volumeText(piece.volume!),
              keep ? 'Keep' : 'Will be deleted',
            ].join(' \u00b7 '),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ResizableToolPanel(
      title: title,
      tooltip: tooltip,
      // The piece list needs room above Cancel / Confirm; the panel is still resizable.
      defaultHeightFraction: pieces.isEmpty ? 0.5 : 0.62,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.call_split,
                size: 16,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Splitting body with tool: $toolSummary',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ),
            ],
          ),
          if (pieces.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('Pieces: untick one to delete it', style: Theme.of(context).textTheme.labelMedium),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 132),
              child: SingleChildScrollView(
                child: Column(
                  key: const ValueKey('split-piece-list'),
                  children: [for (final piece in pieces) _pieceRow(context, piece)],
                ),
              ),
            ),
          ],
          for (final notice in notices)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.warning_amber_rounded, size: 16, color: Theme.of(context).colorScheme.error),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      notice,
                      key: const ValueKey('split-notice'),
                      style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              ToolPanelKeys(onConfirm: onConfirm, onCancel: onCancel),
              TextButton(onPressed: onCancel, child: const Text('Cancel')),
              const SizedBox(width: 8),
              FilledButton(onPressed: onConfirm, child: const Text('Confirm')),
            ],
          ),
        ],
      ),
    );
  }
}
