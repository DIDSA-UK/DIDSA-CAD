/// How several solids that belong together go on the plate, and the choice of it: the same for a file and for Send to slicer.
library;

import 'package:material_ui/material_ui.dart';

enum PlaceAs {
  apart('Separate parts', 'Each is a part of its own, put where there is room.'),
  sideBySide('Side by side', 'Separate parts, as far apart as they are now. Each still stands on the plate.'),
  oneObject('One object', 'Printed in one piece, as it is put together. Parts that touch will be joined: hinges, wheels and other moving parts will not move.');

  const PlaceAs(this.label, this.help);

  final String label;
  final String help;
}

const String kJoinNeedsUpdate = 'This needs a newer DIDSA server than this one. Update the server first.';

/// One of the three. With [canJoin] false the server cannot make one object, and that is said.
class PlaceAsChoice extends StatelessWidget {
  const PlaceAsChoice({super.key, required this.value, required this.onChanged, required this.canJoin});

  final PlaceAs value;
  final ValueChanged<PlaceAs> onChanged;
  final bool canJoin;

  @override
  Widget build(BuildContext context) => RadioGroup<PlaceAs>(
        groupValue: value,
        onChanged: (chosen) => chosen == null ? null : onChanged(chosen),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Divider(),
            for (final way in PlaceAs.values)
              RadioListTile<PlaceAs>(
                key: ValueKey('place-${way.name}'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: way,
                enabled: way != PlaceAs.oneObject || canJoin,
                title: Text(way.label),
                subtitle: Text(way == PlaceAs.oneObject && !canJoin ? kJoinNeedsUpdate : way.help),
              ),
          ],
        ),
      );
}
