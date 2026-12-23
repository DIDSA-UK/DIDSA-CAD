/// How a warning looks: its icon and colour, the list of all of them, and the question before a print that is likely to fail is saved.
library;

import 'package:material_ui/material_ui.dart';

import '../layout/adaptive_sheet.dart';
import 'print_warnings.dart';
import 'slicer_controller.dart';
import 'slicer_pickers.dart' show dialogBody;

/// Each level has its own shape as well as its own colour.
IconData warningIcon(WarningLevel level) => switch (level) {
      WarningLevel.yellow => Icons.info_outline,
      WarningLevel.orange => Icons.warning_amber,
      WarningLevel.red => Icons.dangerous_outlined,
    };

Color warningColor(BuildContext context, WarningLevel level) {
  final theme = Theme.of(context), dark = theme.brightness == Brightness.dark;
  return switch (level) {
    WarningLevel.yellow => dark ? const Color(0xFFE6C84F) : const Color(0xFF7A6000),
    WarningLevel.orange => dark ? const Color(0xFFF2A15A) : const Color(0xFFA84B00),
    WarningLevel.red => theme.colorScheme.error,
  };
}

/// "Likely to fail: supports needed, and 2 more". Tapped, it shows them all.
class WorstWarning extends StatelessWidget {
  const WorstWarning({super.key, required this.warnings, required this.lines, required this.onTap});

  /// The worst first. Not empty.
  final List<PrintWarning> warnings;

  /// The most lines of text.
  final int lines;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final worst = warnings.first, more = warnings.length - 1;
    final color = warningColor(context, worst.level);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(warningIcon(worst.level), size: 16, color: color),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                '${worst.level.word}: ${worst.title}${more == 0 ? '' : ', and $more more'}',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color),
                maxLines: lines,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Every warning, with its cost and its fix. A fix is made at once, and the list follows.
Future<void> showWarnings(BuildContext context, SlicerController slicer) => showAdaptiveSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ListenableBuilder(
          listenable: slicer,
          builder: (context, _) {
            final all = slicer.warnings;
            return SingleChildScrollView(
              key: const ValueKey('warnings'),
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('Before you print', style: Theme.of(context).textTheme.titleLarge),
                  const SizedBox(height: 4),
                  Text(
                    all.isEmpty ? 'Nothing to warn about now.' : 'These are predictions, not promises: a print with no warnings can still fail.',
                    style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                  for (final warning in all) _WarningLine(warning: warning, onFix: slicer.setSettings),
                  const SizedBox(height: 8),
                  Align(alignment: Alignment.centerRight, child: TextButton(key: const ValueKey('warnings-close'), onPressed: () => Navigator.of(context).pop(), child: const Text('Close'))),
                ],
              ),
            );
          },
        ),
      ),
    );

class _WarningLine extends StatelessWidget {
  const _WarningLine({required this.warning, this.onFix});

  final PrintWarning warning;
  final void Function(Map<String, Object> changes)? onFix;

  @override
  Widget build(BuildContext context) {
    final color = warningColor(context, warning.level);
    final fix = onFix == null ? null : warning.fix;
    return Padding(
      key: ValueKey('listed-${warning.id}'),
      padding: const EdgeInsets.only(top: 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(warningIcon(warning.level), size: 22, color: color),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(warning.level.word, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color)),
                Text(warning.text),
                Text(warning.cost, style: TextStyle(fontSize: 13, color: Theme.of(context).colorScheme.onSurfaceVariant)),
                if (fix != null)
                  TextButton(
                    key: ValueKey('fix-${warning.id}'),
                    style: TextButton.styleFrom(padding: EdgeInsets.zero, alignment: Alignment.centerLeft),
                    onPressed: () => onFix!(fix.changes),
                    child: Text(fix.label),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Asked before a file with a red warning is saved or shared. True: the user wants it all the same.
Future<bool> askPrintAnyway(BuildContext context, List<PrintWarning> red) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        key: const ValueKey('print-anyway'),
        title: const Text('This print is likely to fail'),
        scrollable: true,
        content: dialogBody(children: [for (final warning in red) _WarningLine(warning: warning)]),
        actions: [
          TextButton(key: const ValueKey('print-anyway-yes'), onPressed: () => Navigator.of(context).pop(true), child: const Text('Print anyway')),
          FilledButton(key: const ValueKey('print-anyway-no'), onPressed: () => Navigator.of(context).pop(false), child: const Text('Go back')),
        ],
      ),
    ) ??
    false;
