/// The boxes and messages that the slicer's screen is made of.
library;

import 'dart:math' as math;

import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:material_ui/material_ui.dart';

import 'print_warnings.dart' show WarningLevel;
import 'warning_widgets.dart';

/// Keeps its height while [hold]: a number with one more digit, or a message, must not resize the plate under a finger that is dragging.
class Steady extends SingleChildRenderObjectWidget {
  const Steady({super.key, required this.hold, required super.child});

  final bool hold;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderSteady(hold);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) => (renderObject as _RenderSteady).hold = hold;
}

class _RenderSteady extends RenderProxyBox {
  _RenderSteady(this._hold);

  bool _hold;
  double? _height;

  set hold(bool value) {
    if (value == _hold) return;
    _hold = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    child!.layout(_hold ? constraints.tighten(height: _height) : constraints, parentUsesSize: true);
    size = child!.size;
    _height = size.height;
  }
}

class SlicerCard extends StatelessWidget {
  const SlicerCard({super.key, required this.child, this.border, this.onTap, this.padding = const EdgeInsets.symmetric(horizontal: 10, vertical: 7)});

  final Widget child;
  final Color? border;
  final VoidCallback? onTap;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(8), side: BorderSide(color: border ?? theme.dividerColor));
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      shape: shape,
      child: InkWell(
        customBorder: shape,
        onTap: onTap,
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

/// A small box with a name and a value, to tap and change.
class SlicerChoice extends StatelessWidget {
  const SlicerChoice({super.key, required this.label, required this.value, required this.onTap, this.note, this.changed = false, this.level, this.onUnlock});

  final String label;
  final String value;
  final String? note;

  /// Marked with a dot: it is not as the profile has it.
  final bool changed;

  /// The worst warning it causes, marked with a colour and an icon.
  final WarningLevel? level;
  final VoidCallback onTap;

  /// Shows a padlock: the time slider leaves this alone until the padlock is tapped.
  final VoidCallback? onUnlock;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final small = TextStyle(fontSize: 11, color: scheme.onSurfaceVariant);
    final marked = level == null ? null : warningColor(context, level!);
    final box = Semantics(
      button: true,
      label: '$label, $value${changed ? ', changed' : ''}${level == null ? '' : ', ${level!.word}'}${note == null ? '' : '. $note'}',
      excludeSemantics: true,
      onTap: onTap,
      child: SlicerCard(
        border: marked,
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Flexible(child: Text(label, style: small, maxLines: 1, overflow: TextOverflow.ellipsis)),
                if (changed) Padding(padding: const EdgeInsets.only(left: 4), child: Icon(Icons.circle, size: 6, color: scheme.primary)),
                if (level != null) Padding(padding: const EdgeInsets.only(left: 4), child: Icon(warningIcon(level!), size: 12, color: marked)),
                if (onUnlock != null) const SizedBox(width: 18),
              ],
            ),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: math.max(120, MediaQuery.sizeOf(context).width * 0.42)),
                child: Text(value, style: TextStyle(fontWeight: FontWeight.w600, color: level == WarningLevel.red ? marked : null), maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
            if (note != null) Text(note!, style: small, maxLines: 3, overflow: TextOverflow.ellipsis),
          ],
        ),
      ),
    );
    if (onUnlock == null) return box;
    return Stack(
      fit: StackFit.passthrough,
      children: [
        box,
        Positioned(
          top: 0,
          right: 0,
          child: Semantics(
            button: true,
            label: 'Unlock $label for the time slider',
            onTap: onUnlock,
            excludeSemantics: true,
            // Larger than it looks, for a finger.
            child: InkResponse(
              key: ValueKey('unlock-$label'),
              onTap: onUnlock,
              radius: 18,
              child: SizedBox.square(dimension: 38, child: Align(alignment: const Alignment(0.45, -0.6), child: Icon(Icons.lock, size: 14, color: scheme.primary))),
            ),
          ),
        ),
      ],
    );
  }
}

/// Something to know, in words, with what can be done about it.
class SlicerMessage extends StatelessWidget {
  const SlicerMessage({super.key, required this.text, this.bad = false, this.level, this.actions = const []});

  final String text;
  final bool bad;

  /// For a warning about the print, instead of [bad].
  final WarningLevel? level;
  final List<(String, VoidCallback)> actions;

  @override
  Widget build(BuildContext context) {
    final color = level != null ? warningColor(context, level!) : bad ? Theme.of(context).colorScheme.error : Theme.of(context).colorScheme.primary;
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.12), border: Border.all(color: color), borderRadius: BorderRadius.circular(8)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(level != null ? warningIcon(level!) : bad ? Icons.warning_amber : Icons.info_outline, size: 20, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(text, style: const TextStyle(fontSize: 13)),
                if (actions.isNotEmpty)
                  Wrap(
                    children: [
                      for (final (label, action) in actions)
                        TextButton(
                          style: TextButton.styleFrom(padding: const EdgeInsets.only(right: 16), minimumSize: const Size(0, 36), alignment: Alignment.centerLeft),
                          onPressed: action,
                          child: Text(label),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
