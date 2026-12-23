/// What the forms for the user's own printers and filaments are made of.
library;

import 'package:material_ui/material_ui.dart';

import 'my_profiles.dart';
import 'slicer_format.dart';

/// What a field is called, its unit, and what to know about it.
typedef FieldAbout = ({String label, String unit, String help});

/// A number of a printer or a filament. [required] ones cannot be left empty; for the others [base] is what counts then.
class NumberField extends StatelessWidget {
  const NumberField({super.key, required this.name, required this.about, required this.ranges, required this.text, required this.onChanged, this.required = false, this.base, this.note});

  final String name;
  final FieldAbout about;
  final Map<String, NumberRange> ranges;
  final TextEditingController text;
  final VoidCallback onChanged;
  final bool required;
  final double? base;

  /// More about the number that is typed: a warning, not a refusal.
  final String? note;

  static String? wrong(Map<String, NumberRange> ranges, String name, String text, {required bool required}) {
    if (text.trim().isEmpty) return required ? 'Type a number.' : null;
    final value = parseNumber(text);
    return value == null ? 'Type a number.' : checkProfileNumber(ranges, name, value);
  }

  @override
  Widget build(BuildContext context) {
    final from = base == null ? null : '${required ? 'The base has' : 'Empty: as the base has it,'} ${formatNumber(base!)}${about.unit.isEmpty || about.unit == '%' ? '' : ' '}${about.unit}.';
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: TextField(
        key: ValueKey('field-$name'),
        controller: text,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: InputDecoration(
          labelText: about.label,
          suffixText: about.unit,
          errorText: wrong(ranges, name, text.text, required: required),
          helperText: [if (note != null) note!, if (about.help.isNotEmpty) about.help, if (from != null) from].join(' '),
          helperMaxLines: 5,
          helperStyle: note == null ? null : TextStyle(color: Theme.of(context).colorScheme.error),
          errorMaxLines: 3,
          border: const OutlineInputBorder(),
          isDense: true,
        ),
        onChanged: (_) => onChanged(),
      ),
    );
  }
}

class FormHeading extends StatelessWidget {
  const FormHeading(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) =>
      Padding(padding: const EdgeInsets.only(top: 24), child: Semantics(header: true, child: Text(text, style: Theme.of(context).textTheme.titleMedium)));
}

/// The frame of both forms: a title, the fields, and Save with what stands in its way.
class ProfileFormFrame extends StatelessWidget {
  const ProfileFormFrame({super.key, required this.title, required this.children, required this.problem, required this.busy, required this.onSave});

  final String title;
  final List<Widget> children;

  /// What the server, or we, have against it.
  final String? problem;
  final bool busy;

  /// Null when it is not ready to be kept.
  final VoidCallback? onSave;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(toolbarHeight: 48, title: Text(title)),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Not a lazy list: a field that is out of sight must still count.
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
                    ),
                  ),
                  if (problem != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                      child: Text(problem!, key: const ValueKey('form-problem'), maxLines: 5, overflow: TextOverflow.ellipsis, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: FilledButton(key: const ValueKey('form-save'), onPressed: busy ? null : onSave, child: Text(busy ? 'Asking the server…' : 'Save')),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
}
