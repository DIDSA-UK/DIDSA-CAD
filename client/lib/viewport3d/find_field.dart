import 'package:material_ui/material_ui.dart';

/// A search field over a list that is already there. [onSubmitted]: Enter, for the first of what is found by then.
class FindField extends StatefulWidget {
  const FindField({super.key, required this.hint, required this.onChanged, required this.onSubmitted, this.autofocus = false});

  final String hint;
  final ValueChanged<String> onChanged;
  final ValueChanged<String> onSubmitted;
  final bool autofocus;

  @override
  State<FindField> createState() => _FindFieldState();
}

class _FindFieldState extends State<FindField> {
  final TextEditingController _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _changed(String to) {
    setState(() {}); // The cross comes and goes.
    widget.onChanged(to);
  }

  @override
  Widget build(BuildContext context) => TextField(
        controller: _text,
        autofocus: widget.autofocus,
        textInputAction: TextInputAction.search,
        autocorrect: false,
        decoration: InputDecoration(
          isDense: true,
          hintText: widget.hint,
          border: const OutlineInputBorder(),
          prefixIcon: const Icon(Icons.search, size: 20),
          suffixIcon: _text.text.isEmpty
              ? null
              : IconButton(
                  tooltip: 'Clear',
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: () {
                    _text.clear();
                    _changed('');
                  },
                ),
        ),
        onChanged: _changed,
        onSubmitted: widget.onSubmitted,
      );
}
