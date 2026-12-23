/// The Copies tool: how many, an even grid, or as many as fit. The copies are ghosts on the plate until they are accepted.
library;

import 'package:material_ui/material_ui.dart';

import 'slicer_controller.dart';
import 'slicer_format.dart';
import 'slicer_pickers.dart';

/// From this many parts in one print on, it is said what can go wrong.
const int kManyParts = 5;

/// Makes the ghosts into parts, and says how many.
class AddCopiesButton extends StatelessWidget {
  const AddCopiesButton({super.key, required this.slicer});

  final SlicerController slicer;

  @override
  Widget build(BuildContext context) {
    final adds = slicer.copiesPlan?.adds ?? 0;
    return FilledButton(
      key: const ValueKey('copies-add'),
      onPressed: adds > 0 ? slicer.addCopies : null,
      child: Text(adds == 0 ? 'Nothing to add' : adds == 1 ? 'Add 1 copy' : 'Add $adds copies', maxLines: 1, overflow: TextOverflow.ellipsis),
    );
  }
}

/// [number] draws a box with a name and a value to tap. Without [withButton], an [AddCopiesButton] belongs somewhere near.
List<Widget> copiesControls(
  BuildContext context,
  SlicerController slicer, {
  required Widget Function(String key, String label, String value, VoidCallback onTap) number,
  required TextStyle small,
  required bool withButton,
}) {
  final part = slicer.selected!, choice = slicer.copyChoice, plan = slicer.copiesPlan;

  Future<void> type(String title, double value, String help, {required bool whole, double low = 1, required double high, required void Function(double) set}) async {
    final answer = await editNumber(
      context,
      title: title,
      unit: whole ? '' : 'mm',
      help: help,
      value: value,
      usual: null,
      changed: false,
      check: (v) => v < low || v > high || (whole && v != v.roundToDouble()) ? 'Choose ${whole ? 'a whole number ' : ''}from ${formatNumber(low)} to ${formatNumber(high)}${whole ? '' : ' mm'}.' : null,
    );
    if (answer?.value case final double typed) set(typed);
  }

  final adds = plan?.adds ?? 0;
  final most = kMostInAll - slicer.partsInAll;
  final notes = [
    if (plan != null) ...[
      if (plan.elsewhere > 0) '${plan.fitting} here and ${plan.elsewhere} on more plates.',
      if (choice.way == CopyWay.number && adds < choice.count && plan.elsewhere == 0 && most > 0) 'There is room for $adds.',
      if (plan.misfits > 0) plan.misfits == 1 ? 'The red one does not fit, and will not be added.' : 'The ${plan.misfits} red ones do not fit, and will not be added.',
      if (choice.way == CopyWay.fill && adds == 0) 'There is no room for another.',
    ],
    if (most <= 0) 'There are $kMostInAll parts already, and that is the most.',
    if (slicer.parts.length + (plan?.fitting ?? 0) >= kManyParts) 'If one comes loose while printing it can spoil the others.',
  ];
  return [
    for (final (way, label) in const [(CopyWay.number, 'How many'), (CopyWay.grid, 'Grid'), (CopyWay.fill, 'Fill plate')])
      ChoiceChip(
        key: ValueKey('copies-${way.name}'),
        showCheckmark: false,
        visualDensity: VisualDensity.compact,
        label: Text(label),
        selected: choice.way == way,
        onSelected: (_) => slicer.chooseCopies(way: way),
      ),
    ...switch (choice.way) {
      CopyWay.number => [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(key: const ValueKey('copies-fewer'), tooltip: 'One less', onPressed: choice.count > 1 ? () => slicer.chooseCopies(count: choice.count - 1) : null, icon: const Icon(Icons.remove)),
              Flexible(
                child: number(
                  'copies-count',
                  'Copies to add',
                  '${choice.count}',
                  () => type('Copies to add', choice.count.toDouble(), 'How many more of ${part.name}. What does not fit here goes on more plates.',
                      whole: true, high: kMostInAll - 1, set: (v) => slicer.chooseCopies(count: v.round())),
                ),
              ),
              IconButton(key: const ValueKey('copies-more'), tooltip: 'One more', onPressed: choice.count < most ? () => slicer.chooseCopies(count: choice.count + 1) : null, icon: const Icon(Icons.add)),
            ],
          ),
        ],
      CopyWay.grid => [
          number('copies-across', 'Across', '${choice.across}',
              () => type('Across', choice.across.toDouble(), 'How many side by side, with the part itself.', whole: true, high: kMostOnPlate.toDouble(), set: (v) => slicer.chooseCopies(across: v.round()))),
          number('copies-back', 'Back', '${choice.back}',
              () => type('Back', choice.back.toDouble(), 'How many from front to back, with the part itself.', whole: true, high: kMostOnPlate.toDouble(), set: (v) => slicer.chooseCopies(back: v.round()))),
          number('copies-gap', 'Gap', '${formatNumber(choice.gap)} mm',
              () => type('Gap', choice.gap, 'The room between one and the next.', whole: false, low: 0, high: 100, set: (v) => slicer.chooseCopies(gap: v))),
        ],
      CopyWay.fill => const [],
    },
    if (withButton) AddCopiesButton(slicer: slicer),
    if (notes.isNotEmpty) Text(notes.join(' '), key: const ValueKey('copies-note'), style: small),
  ];
}
