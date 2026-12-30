import 'package:material_ui/material_ui.dart';

import 'keyboard_shortcuts.dart';
import 'resizable_tool_panel.dart';

/// What a Wrap makes of the sketch laid on the face. `raise` and `engrave` act on the face's own body.
enum WrapOutput {
  raise('raise', 'Raise'),
  engrave('engrave', 'Engrave'),
  body('body', 'New body'),
  surface('surface', 'Surface');

  const WrapOutput(this.apiValue, this.label);

  final String apiValue;
  final String label;

  static WrapOutput fromApiValue(String value) => values.firstWhere((o) => o.apiValue == value, orElse: () => WrapOutput.raise);
}

/// Everything [WrapPanel] sets. [height] is null while its field holds no number above zero; [turnDegrees] likewise for no number at all.
/// Lengths are mm.
@immutable
class WrapValues {
  const WrapValues({this.output = WrapOutput.raise, this.height = 1, this.otherSide = false, this.turnDegrees = 0, this.mirrored = false});

  final WrapOutput output;
  final double? height;
  final bool otherSide;
  final double? turnDegrees;
  final bool mirrored;

  /// Whether the server can be asked: a Surface has no height.
  bool get isValid => turnDegrees != null && (output == WrapOutput.surface || height != null);

  WrapValues copyWith({WrapOutput? output, bool? otherSide, bool? mirrored}) => WrapValues(
        output: output ?? this.output,
        height: height,
        otherSide: otherSide ?? this.otherSide,
        turnDegrees: turnDegrees,
        mirrored: mirrored ?? this.mirrored,
      );

  @override
  bool operator ==(Object other) =>
      other is WrapValues &&
      other.output == output &&
      other.height == height &&
      other.otherSide == otherSide &&
      other.turnDegrees == turnDegrees &&
      other.mirrored == mirrored;

  @override
  int get hashCode => Object.hash(output, height, otherSide, turnDegrees, mirrored);
}

/// The Wrap tool's panel. The face is picked in the viewport by the caller, which also shows the preview.
class WrapPanel extends StatefulWidget {
  const WrapPanel({
    super.key,
    this.title = 'Wrap',
    this.tooltip,
    this.initialValues = const WrapValues(),
    required this.hasFace,
    this.error,
    required this.onChanged,
    required this.onConfirm,
    required this.onCancel,
  });

  final String title;
  final String? tooltip;
  final WrapValues initialValues;
  final bool hasFace;

  /// The server's message for what it last refused, shown until something it accepts.
  final String? error;

  final ValueChanged<WrapValues> onChanged;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  @override
  State<WrapPanel> createState() => _WrapPanelState();
}

class _WrapPanelState extends State<WrapPanel> {
  late WrapValues _values = widget.initialValues;
  late final TextEditingController _height = TextEditingController(text: _format(widget.initialValues.height ?? 1));
  late final TextEditingController _turn = TextEditingController(text: _format(widget.initialValues.turnDegrees ?? 0));

  @override
  void dispose() {
    _height.dispose();
    _turn.dispose();
    super.dispose();
  }

  static String _format(double value) => value == value.roundToDouble() ? value.toStringAsFixed(0) : value.toString();

  static double? _number(String text) {
    final value = double.tryParse(text.trim().replaceAll(',', '.'));
    return value != null && value.isFinite ? value : null;
  }

  void _set(WrapValues values) {
    if (values == _values) return;
    setState(() => _values = values);
    widget.onChanged(values);
  }

  void _typed() {
    final height = _number(_height.text);
    _set(WrapValues(
      output: _values.output,
      height: height != null && height > 0 ? height : null,
      otherSide: _values.otherSide,
      turnDegrees: _number(_turn.text),
      mirrored: _values.mirrored,
    ));
  }

  bool get _canConfirm => widget.hasFace && _values.isValid;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final error = widget.error;
    return ResizableToolPanel(
      title: widget.title,
      tooltip: widget.tooltip,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final output in WrapOutput.values)
                ChoiceChip(
                  label: Text(output.label),
                  selected: _values.output == output,
                  onSelected: (_) => _set(_values.copyWith(output: output)),
                ),
            ],
          ),
          if (_values.output != WrapOutput.surface) ...[
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('wrap-height'),
              controller: _height,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                labelText: 'Height (mm)',
                errorText: _values.height == null ? 'Enter a height above 0' : null,
              ),
              onChanged: (_) => _typed(),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(widget.hasFace ? Icons.check_circle_outline : Icons.touch_app_outlined, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.hasFace ? 'Face selected' : 'Tap a curved face',
                  key: const ValueKey('wrap-face'),
                  style: TextStyle(color: widget.hasFace ? theme.colorScheme.onSurfaceVariant : theme.colorScheme.error, fontSize: 12),
                ),
              ),
            ],
          ),
          if (error != null) ...[
            const SizedBox(height: 8),
            Text(error, key: const ValueKey('wrap-error'), style: TextStyle(color: theme.colorScheme.error)),
          ],
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('Other side'),
            value: _values.otherSide,
            onChanged: (on) => _set(_values.copyWith(otherSide: on)),
          ),
          TextField(
            key: const ValueKey('wrap-turn'),
            controller: _turn,
            keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
            decoration: InputDecoration(labelText: 'Turn (°)', errorText: _values.turnDegrees == null ? 'Enter an angle' : null),
            onChanged: (_) => _typed(),
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('Mirrored'),
            value: _values.mirrored,
            onChanged: (on) => _set(_values.copyWith(mirrored: on)),
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              ToolPanelKeys(onConfirm: _canConfirm ? widget.onConfirm : null, onCancel: widget.onCancel),
              TextButton(onPressed: widget.onCancel, child: const Text('Cancel')),
              const SizedBox(width: 8),
              FilledButton(onPressed: _canConfirm ? widget.onConfirm : null, child: const Text('Done')),
            ],
          ),
        ],
      ),
    );
  }
}
