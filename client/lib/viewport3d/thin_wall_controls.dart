import 'package:material_ui/material_ui.dart';

/// On-device feedback ("add option to thicken in, out or from the middle"): which side of the sketched wire a thin wall grows on -
/// mirrors the backend's `thickness_direction` string values exactly, same `apiValue` / `fromApiValue` convention as `ExtrudeType`.
/// For a closed profile it reads against the profile's material (out = away from it); an open line has its own reading, see [ThinWallLabels].
enum ThicknessDirection {
  outward,
  inward,
  symmetric;

  String get apiValue => name;

  static ThicknessDirection fromApiValue(String value) =>
      ThicknessDirection.values.firstWhere((d) => d.apiValue == value, orElse: () => ThicknessDirection.outward);
}

/// What a panel calls the three sides a wall can grow on.
enum ThinWallLabels {
  /// A closed shape has an inside and an outside.
  closed('Out', 'In', 'Middle'),

  /// Extrude and Sweep of an open line: side 1 is the left of the line as drawn, "both sides" puts half the wall on each.
  openLine('Side 1', 'Side 2', 'Both sides'),

  /// Revolve of an open line, read against the axis.
  aroundAxis('Away from axis', 'Toward axis', 'Both sides');

  final String outward, inward, symmetric;
  const ThinWallLabels(this.outward, this.inward, this.symmetric);
}

/// The thin-wall block Extrude, Revolve and Sweep share (Flutter-testing feedback 2026-11-11, item 5, lifted out of `ExtrudePanel` rather than
/// copied): a checkbox, a wall-thickness field and the side it grows on. A dumb display: the owner keeps the state and the
/// controller, and re-reads [controller] when [onChanged] fires.
class ThinWallControls extends StatelessWidget {
  const ThinWallControls({
    super.key,
    required this.title,
    required this.isThin,
    required this.onThinChanged,
    required this.controller,
    required this.direction,
    required this.onDirectionChanged,
    required this.onChanged,
    this.thinDisabledSubtitle,
    this.locked = false,
    this.lockedHint,
    this.labels = ThinWallLabels.closed,
  });

  /// The checkbox label ("Thin extrude" / "Thin wall").
  final String title;
  final bool isThin;

  /// Null disables the checkbox (Extrude: draft is on).
  final ValueChanged<bool>? onThinChanged;
  final TextEditingController controller;
  final ThicknessDirection direction;
  final ValueChanged<ThicknessDirection> onDirectionChanged;

  /// The thickness field was edited.
  final VoidCallback onChanged;

  /// Shown under the checkbox while [onThinChanged] is null ("Not available with draft").
  final String? thinDisabledSubtitle;

  /// Thin is on and cannot be turned off (a Sketch with only an open line can only make a wall).
  final bool locked;
  final String? lockedHint;

  final ThinWallLabels labels;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CheckboxListTile(
          key: const ValueKey('thin-wall-toggle'),
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(title),
          subtitle: locked
              ? (lockedHint == null ? null : Text(lockedHint!))
              : (onThinChanged == null && thinDisabledSubtitle != null ? Text(thinDisabledSubtitle!) : null),
          value: isThin || locked,
          onChanged: locked || onThinChanged == null ? null : (value) => onThinChanged!(value ?? false),
        ),
        if (isThin || locked) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: TextField(
              key: const ValueKey('thin-wall-thickness'),
              controller: controller,
              keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
              decoration: const InputDecoration(labelText: 'Wall thickness'),
              onChanged: (_) => onChanged(),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SegmentedButton<ThicknessDirection>(
              key: const ValueKey('thin-wall-direction'),
              segments: [
                ButtonSegment(value: ThicknessDirection.outward, label: Text(labels.outward)),
                ButtonSegment(value: ThicknessDirection.inward, label: Text(labels.inward)),
                ButtonSegment(value: ThicknessDirection.symmetric, label: Text(labels.symmetric)),
              ],
              selected: {direction},
              onSelectionChanged: (selection) => onDirectionChanged(selection.first),
            ),
          ),
        ],
      ],
    );
  }
}
