import 'package:material_ui/material_ui.dart';

/// A line in a tool panel for something the backend did differently from what was asked, or left out: the warnings of a Split, a Thicken or
/// an Extrude.
class ToolNotice extends StatelessWidget {
  final String text;
  final Key? textKey;

  const ToolNotice(this.text, {super.key, this.textKey});

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.error;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, size: 16, color: color),
          const SizedBox(width: 6),
          Expanded(child: Text(text, key: textKey, style: TextStyle(color: color, fontSize: 12))),
        ],
      ),
    );
  }
}

/// The Sketch has a closed shape and an open line as well: the tool uses the shape only (`docs/extrude-scope.md` D4).
class OpenLineIgnoredNote extends StatelessWidget {
  const OpenLineIgnoredNote({super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text(
          'The open line in this sketch is not used',
          key: const ValueKey('open-line-ignored'),
          style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 12),
        ),
      );
}

/// The backend's warnings (`"<code>: <sentence>"`) as the lines a panel shows.
List<String> warningSentences(Iterable<String> warnings) => [for (final w in warnings) w.replaceFirst(RegExp(r'^[a-z_]+: '), '')];
