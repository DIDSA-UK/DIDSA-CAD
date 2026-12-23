/// The slicer's lists and small editors: choose a printer or a filament, change one setting, give a price. Each answers with what was chosen, or null.
library;

import 'package:material_ui/material_ui.dart';

import '../layout/adaptive_sheet.dart';
import '../layout/layout_mode.dart';
import 'my_profiles.dart';
import 'slicer_api.dart';
import 'slicer_controller.dart';
import 'slicer_format.dart';

/// Keeps a dialog's text at a readable width on a PC.
Widget dialogBody({required List<Widget> children}) => ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 400),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: children),
    );

const String kNotTested = 'Not tested by us';
const String kNotCheckable = "We can't fully check this printer's file";

/// A long list with a search box above it.
class _SearchList<T> extends StatefulWidget {
  const _SearchList({required this.title, required this.hint, required this.all, required this.text, required this.line, this.own});

  final String title;
  final String hint;
  final List<T> all;
  final String Function(T) text;
  final Widget Function(BuildContext, T) line;

  /// The way to the user's own, and what it is called. Null when there is none.
  final String? own;

  @override
  State<_SearchList<T>> createState() => _SearchListState<T>();
}

class _SearchListState<T> extends State<_SearchList<T>> {
  late List<T> _found = widget.all;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.85,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text(widget.title, style: Theme.of(context).textTheme.titleLarge),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  key: const ValueKey('picker-search'),
                  autofocus: LayoutModeScope.isDesktop(context), // on a phone the keyboard would hide half the list
                  decoration: InputDecoration(prefixIcon: const Icon(Icons.search), hintText: widget.hint, isDense: true),
                  onChanged: (query) => setState(() => _found = search(widget.all, query, widget.text)),
                ),
              ),
              if (widget.own case final own?)
                ListTile(
                  key: const ValueKey('picker-own'),
                  leading: const Icon(Icons.edit_note),
                  title: Text(own),
                  subtitle: const Text('Add, change or share'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).pop(kOpenMine),
                ),
              Expanded(
                child: _found.isEmpty
                    ? const Center(child: Text('Nothing matches. Try fewer words.'))
                    : ListView.builder(itemCount: _found.length, itemBuilder: (context, i) => widget.line(context, _found[i])),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The answer of [pickPrinter] and [pickFilament] for "show me my own". No id has a space in it.
const String kOpenMine = 'open mine';

/// "Based on Acme Boxy". Null for one of the server's.
String? _basedOn(MyProfile? own) => own == null ? null : ['Yours', if (own.baseName.isNotEmpty) 'based on ${printerDisplayName(own.baseName)}'].join(', ');

/// An id, or [kOpenMine]. The user's own, [mine], come first.
Future<String?> pickPrinter(BuildContext context, {required List<PrinterSummary> printers, List<MyPrinter> mine = const [], String? chosen, bool offersOwn = false}) => showAdaptiveSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (context) => _SearchList<PrinterSummary>(
        title: 'Printer',
        hint: 'Maker, model or nozzle size',
        own: offersOwn ? 'My printers' : null,
        all: [for (final own in mine) PrinterSummary.own(own, printers.where((p) => p.id == own.base).firstOrNull), ...printers],
        text: (p) => '${p.maker} ${p.name}',
        line: (context, p) {
          final notes = [if (_basedOn(p.own) case final own?) own, if (p.own != null || !isTestedPrinter(p.name)) kNotTested, if (!p.checked) kNotCheckable];
          return ListTile(
            key: ValueKey('printer-${p.id}'),
            title: Text(printerDisplayName(p.name)),
            subtitle: Text(['${formatNumber(p.nozzleMm)} mm nozzle', ...notes].join(' · ')),
            selected: p.id == chosen,
            trailing: p.id == chosen ? const Icon(Icons.check) : null,
            onTap: () => Navigator.of(context).pop(p.id),
          );
        },
      ),
    );

/// An id, or [kOpenMine].
Future<String?> pickFilament(BuildContext context, {required List<Filament> filaments, String? chosen, bool offersOwn = false}) => showAdaptiveSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (context) => _SearchList<Filament>(
        title: 'Filament',
        hint: 'Maker or type, such as PLA or PETG',
        own: offersOwn ? 'My filaments' : null,
        all: [...filaments.where((f) => f.own != null), ...filaments.where((f) => f.own == null)],
        text: (f) => '${f.type} ${f.name}',
        line: (context, f) => ListTile(
          key: ValueKey('filament-${f.id}'),
          title: Text(f.name),
          subtitle: Text([if (_basedOn(f.own) case final own?) own, f.type, if (nozzleRange(f) case final range?) 'nozzle $range'].join(' · ')),
          selected: f.id == chosen,
          trailing: f.id == chosen ? const Icon(Icons.check) : null,
          onTap: () => Navigator.of(context).pop(f.id),
        ),
      ),
    );

/// "190 to 230 °C". Null when the profile gives none: the server then sends the usual temperature twice.
String? nozzleRange(Filament filament) {
  final low = filament.nozzleLowC, high = filament.nozzleHighC;
  return low == null || high == null || high <= low ? null : '${formatNumber(low)} to ${formatNumber(high)} °C';
}

/// One setting's value, or [back] for "as the profile has it".
class SettingAnswer {
  const SettingAnswer(Object this.value) : quality = null;
  const SettingAnswer.back()
      : value = null,
        quality = null;
  const SettingAnswer.quality(String this.quality) : value = null;

  final Object? value;
  final String? quality;
}

/// Asks for a number. [check] says what is wrong with one, or null; [note] says more about it as it is typed.
Future<SettingAnswer?> editNumber(
  BuildContext context, {
  required String title,
  required String unit,
  required String help,
  required double value,
  required double? usual,
  required bool changed,
  required String? Function(double) check,
  String? Function(double)? note,
  Object Function(double)? convert,
  List<PrintQuality> qualities = const [],
  String? quality,
  bool signed = false,
}) =>
    showDialog<SettingAnswer>(
      context: context,
      builder: (context) => _NumberDialog(
        title: title,
        unit: unit,
        help: help,
        value: value,
        usual: usual,
        changed: changed,
        check: check,
        note: note,
        convert: convert ?? (v) => v,
        qualities: qualities,
        quality: quality,
        signed: signed,
      ),
    );

class _NumberDialog extends StatefulWidget {
  const _NumberDialog({
    required this.title,
    required this.unit,
    required this.help,
    required this.value,
    required this.usual,
    required this.changed,
    required this.check,
    required this.note,
    required this.convert,
    required this.qualities,
    required this.quality,
    required this.signed,
  });

  final String title;
  final String unit;
  final String help;
  final double value;
  final double? usual;
  final bool changed;
  final String? Function(double) check;
  final String? Function(double)? note;
  final Object Function(double) convert;
  final List<PrintQuality> qualities;
  final String? quality;

  /// Some phones' number keys have no minus unless asked.
  final bool signed;

  @override
  State<_NumberDialog> createState() => _NumberDialogState();
}

class _NumberDialogState extends State<_NumberDialog> {
  late final TextEditingController _text = TextEditingController(text: formatNumber(widget.value))
    ..selection = TextSelection(baseOffset: 0, extentOffset: formatNumber(widget.value).length);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  String? get _wrong {
    final value = parseNumber(_text.text);
    return value == null ? 'Type a number.' : widget.check(value);
  }

  void _done() {
    if (_wrong != null) return;
    // Left as it was: the box shows a rounded number, which must not count as a change.
    if (_text.text == formatNumber(widget.value)) return Navigator.of(context).pop();
    Navigator.of(context).pop(SettingAnswer(widget.convert(parseNumber(_text.text)!)));
  }

  @override
  Widget build(BuildContext context) {
    final value = parseNumber(_text.text);
    final wrong = _wrong;
    final usual = widget.usual;
    return AlertDialog(
      title: Text(widget.title),
      scrollable: true,
      content: dialogBody(
        children: [
          Text(widget.help),
          if (widget.qualities.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final q in widget.qualities)
                  ChoiceChip(
                    key: ValueKey('quality-${q.id}'),
                    label: Text(q.name),
                    selected: q.id == widget.quality && !widget.changed,
                    onSelected: (_) => Navigator.of(context).pop(SettingAnswer.quality(q.id)),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 16),
          TextField(
            key: const ValueKey('setting-field'),
            controller: _text,
            autofocus: true,
            keyboardType: TextInputType.numberWithOptions(decimal: true, signed: widget.signed),
            decoration: InputDecoration(suffixText: widget.unit, errorText: wrong, errorMaxLines: 3, helperText: value == null ? null : widget.note?.call(value), helperMaxLines: 3),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _done(),
          ),
        ],
      ),
      actions: [
        if (widget.changed && usual != null)
          TextButton(
            key: const ValueKey('setting-back'),
            onPressed: () => Navigator.of(context).pop(const SettingAnswer.back()),
            child: Text('Back to ${formatNumber(usual)}${widget.unit == '%' ? '' : ' '}${widget.unit}'),
          ),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(key: const ValueKey('setting-ok'), onPressed: wrong == null ? _done : null, child: const Text('OK')),
      ],
    );
  }
}

/// Asks for one of a few words, each with a line on what it does.
Future<String?> pickWord(BuildContext context, {required String title, String about = '', required String chosen, required List<({String value, String label, String help})> words}) =>
    showAdaptiveSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(padding: const EdgeInsets.fromLTRB(16, 16, 16, 4), child: Text(title, style: Theme.of(context).textTheme.titleLarge)),
              if (about.isNotEmpty) Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 4), child: Text(about)),
              for (final word in words)
                ListTile(
                  key: ValueKey('word-${word.value}'),
                  title: Text(word.label),
                  subtitle: word.help.isEmpty ? null : Text(word.help),
                  selected: word.value == chosen,
                  trailing: word.value == chosen ? const Icon(Icons.check) : null,
                  onTap: () => Navigator.of(context).pop(word.value),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );

/// Asks what a kilogram of [filament] costs. A null price in the answer means "forget it".
Future<({double? price, String currency})?> askPrice(BuildContext context, {required String filament, double? price, required String currency}) =>
    showDialog<({double? price, String currency})>(
      context: context,
      builder: (context) => _PriceDialog(filament: filament, price: price, currency: currency),
    );

class _PriceDialog extends StatefulWidget {
  const _PriceDialog({required this.filament, required this.price, required this.currency});

  final String filament;
  final double? price;
  final String currency;

  @override
  State<_PriceDialog> createState() => _PriceDialogState();
}

class _PriceDialogState extends State<_PriceDialog> {
  late final TextEditingController _price = TextEditingController(text: widget.price == null ? '' : formatNumber(widget.price!));
  late final TextEditingController _currency = TextEditingController(text: widget.currency);

  @override
  void dispose() {
    _price.dispose();
    _currency.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final value = parseNumber(_price.text);
    final fine = value != null && value >= 0;
    void done() {
      if (fine) Navigator.of(context).pop((price: value, currency: _currency.text));
    }

    return AlertDialog(
      title: const Text('Price of 1 kg'),
      scrollable: true,
      content: dialogBody(
        children: [
          Text('What does a kilogram of ${widget.filament} cost you? It is kept on this device and used to work out what each print costs.'),
          const SizedBox(height: 16),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 84,
                child: TextField(key: const ValueKey('price-currency'), controller: _currency, maxLength: 4, decoration: const InputDecoration(labelText: 'Currency', counterText: '')),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  key: const ValueKey('price-field'),
                  controller: _price,
                  autofocus: true,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(labelText: 'Price', errorText: _price.text.isEmpty || fine ? null : 'Type a price.'),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => done(),
                ),
              ),
            ],
          ),
        ],
      ),
      actions: [
        if (widget.price != null)
          TextButton(onPressed: () => Navigator.of(context).pop((price: null, currency: _currency.text)), child: const Text('Forget it')),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(key: const ValueKey('price-ok'), onPressed: fine ? done : null, child: const Text('OK')),
      ],
    );
  }
}
