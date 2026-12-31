import 'package:material_ui/material_ui.dart';

import 'section_drawing.dart' show mmText;

/// A small field for a number that is used as it is typed. It shows [value] unless the user is in it.
class NumberBox extends StatefulWidget {
  const NumberBox({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.unit = 'mm',
    this.empty,
    this.least,
    this.above,
    this.most = 1e6,
    this.width = 104,
  });

  final String label;

  /// Null shows [empty].
  final double? value;

  /// With null when the field was emptied, which only a field with [empty] takes. Null while nothing can be changed.
  final ValueChanged<double?>? onChanged;
  final String unit;

  /// What counts while nothing is typed: shown faintly.
  final String? empty;

  /// The least that is taken, and what it must be more than.
  final double? least;
  final double? above;

  /// The most that is taken: the server's limit.
  final double most;
  final double width;

  @override
  State<NumberBox> createState() => _NumberBoxState();
}

class _NumberBoxState extends State<NumberBox> {
  late final TextEditingController _text = TextEditingController(text: _shown);
  final FocusNode _focus = FocusNode();
  bool _wrong = false, _typing = false;

  String get _shown => widget.value == null ? '' : mmText(widget.value!);

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      _typing = false;
      if (!_focus.hasFocus) _show();
    });
  }

  @override
  void didUpdateWidget(NumberBox old) {
    super.didUpdateWidget(old);
    if (_focus.hasFocus) {
      if (old.value == widget.value) return;
      // What was typed comes back, perhaps in another form (-45 degrees as 315): it stays as typed.
      if (_typing) {
        _typing = false;
        return;
      }
    }
    _show(quiet: true);
  }

  void _show({bool quiet = false}) {
    if (_text.text != _shown) _text.text = _shown;
    if (!_wrong) return;
    _wrong = false;
    if (!quiet && mounted) setState(() {});
  }

  static double? _read(String text) => double.tryParse(text.trim().replaceAll(',', '.'));

  void _typed(String text) {
    final empty = text.trim().isEmpty, value = _read(text);
    final ok = empty
        ? widget.empty != null
        : value != null && value.abs() <= widget.most && (widget.least == null || value >= widget.least!) && (widget.above == null || value > widget.above!);
    if (_wrong == ok) setState(() => _wrong = !ok);
    if (!ok || value == widget.value) return;
    _typing = true;
    widget.onChanged?.call(value);
  }

  @override
  void dispose() {
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
        width: widget.width,
        child: TextField(
          controller: _text,
          focusNode: _focus,
          enabled: widget.onChanged != null,
          keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
          onChanged: _typed,
          decoration: InputDecoration(
            labelText: widget.label,
            hintText: widget.empty,
            floatingLabelBehavior: FloatingLabelBehavior.always,
            suffixText: widget.unit,
            isDense: true,
            border: const OutlineInputBorder(),
            // Only the colour: words would move what is below while one types.
            errorText: _wrong ? '' : null,
            errorStyle: const TextStyle(height: 0, fontSize: 0),
          ),
        ),
      );
}
