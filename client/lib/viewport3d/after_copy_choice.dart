import 'package:material_ui/material_ui.dart';

/// "After copying": Open the copy / Keep working on the original. Shared by the copy dialog and Save As of the root.
class AfterCopyChoice extends StatelessWidget {
  const AfterCopyChoice({super.key, required this.openCopy, required this.onChanged});

  final bool openCopy;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('After copying', style: Theme.of(context).textTheme.labelMedium),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          children: [
            ChoiceChip(
              key: const ValueKey('after-copy-open'),
              label: const Text('Open the copy'),
              selected: openCopy,
              onSelected: (_) => onChanged(true),
            ),
            ChoiceChip(
              key: const ValueKey('after-copy-keep'),
              label: const Text('Keep working on the original'),
              selected: !openCopy,
              onSelected: (_) => onChanged(false),
            ),
          ],
        ),
      ],
    );
  }
}
