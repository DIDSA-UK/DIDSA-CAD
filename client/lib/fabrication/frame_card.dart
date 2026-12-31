import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../layout/layout_mode.dart';
import '../viewport3d/keyboard_shortcuts.dart';
import '../viewport3d/resizable_tool_panel.dart' show BottomToolPanelFrame;
import 'fabrication_tool.dart';

/// What the arrow keys do while a card is open: it sets them, and the screen that has the keyboard calls them.
class FrameCardKeys {
  Object? _of;
  VoidCallback? _previous, _next;
  VoidCallback? get previous => _previous;
  VoidCallback? get next => _next;

  void take(Object card, {required VoidCallback previous, required VoidCallback next}) => _set(card, previous, next);

  void _set(Object? card, VoidCallback? previous, VoidCallback? next) {
    _of = card;
    _previous = previous;
    _next = next;
  }

  /// A card that is replaced goes after the new one has come: that one keeps them.
  void release(Object card) {
    if (_of == card) _set(null, null, null);
  }
}

/// A card in the place of the frame's panel, about one thing of it: a joint, a member, the cut list. Esc, Enter and the cross close it. On a
/// phone it leaves the upper half of the screen to the view.
class FrameCard extends StatelessWidget {
  const FrameCard({super.key, required this.title, this.about = '', this.busy = false, required this.onClose, this.actions = const [], this.fixedHeight = false, this.tool, required this.children});

  final String title;

  /// More about it, small.
  final String about;

  /// Waiting for the server.
  final bool busy;
  final VoidCallback onClose;
  final List<Widget> actions;

  /// On a phone always as high as it may be, however little is in it.
  final bool fixedHeight;
  final List<Widget> children;

  /// Its Undo and Redo, and why it did not take the last change. Null where nothing is changed.
  final FabricationTool? tool;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final header = Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 4, 0),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, key: const ValueKey('frame-card-title'), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16), overflow: TextOverflow.ellipsis),
            if (about.isNotEmpty) Text(about, key: const ValueKey('frame-card-about'), style: theme.textTheme.bodySmall, overflow: TextOverflow.ellipsis),
          ]),
        ),
        SizedBox.square(dimension: 16, child: busy ? const CircularProgressIndicator(key: ValueKey('frame-card-busy'), strokeWidth: 2) : null),
        ...actions,
        if (tool case final tool?) ...[
          IconButton(
            key: const ValueKey('frame-card-undo'),
            tooltip: 'Undo',
            icon: const Icon(Icons.undo),
            visualDensity: VisualDensity.compact,
            onPressed: tool.canUndo ? tool.undo : null,
          ),
          IconButton(
            key: const ValueKey('frame-card-redo'),
            tooltip: 'Redo',
            icon: const Icon(Icons.redo),
            visualDensity: VisualDensity.compact,
            onPressed: tool.canRedo ? tool.redo : null,
          ),
        ],
        ToolPanelKeys(onConfirm: onClose, onCancel: onClose),
        IconButton(key: const ValueKey('frame-card-close'), tooltip: 'Close', icon: const Icon(Icons.close), onPressed: onClose),
      ]),
    );
    final wrong = tool?.error;
    final body = Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (wrong != null)
          Row(children: [
            Expanded(
              child: Text(wrong, key: const ValueKey('frame-card-error'), style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
            ),
            if (tool!.canRetry) TextButton(key: const ValueKey('frame-card-retry'), onPressed: tool!.retry, child: const Text('Try again')),
          ]),
        ...children,
      ]),
    );
    if (LayoutModeScope.isDesktop(context)) {
      return BottomToolPanelFrame(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [header, body]));
    }
    final screen = MediaQuery.sizeOf(context).height, keyboard = MediaQuery.viewInsetsOf(context).bottom;
    // Lying down, half of the height is too little to work in.
    final room = screen - keyboard, most = math.max(room * 0.5, math.min(room * 0.8, 280.0));
    return BottomToolPanelFrame(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: most, minHeight: fixedHeight ? most : 0),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          header,
          Flexible(fit: fixedHeight ? FlexFit.tight : FlexFit.loose, child: SingleChildScrollView(child: body)),
        ]),
      ),
    );
  }
}
