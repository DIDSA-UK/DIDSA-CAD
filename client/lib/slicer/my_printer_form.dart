/// A printer of the user's own: one of the server's to start from, and the numbers that are different. It is kept only when the user has said
/// that the size and the temperatures are right, and that goes again as soon as one of them is changed.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'my_form_parts.dart';
import 'my_profiles.dart';
import 'plate_geometry.dart' show PlateBounds;
import 'slicer_api.dart';
import 'slicer_controller.dart';
import 'slicer_format.dart';
import 'slicer_pickers.dart';

const Map<String, FieldAbout> _fields = {
  'width_mm': (label: 'Width (left to right)', unit: 'mm', help: ''),
  'depth_mm': (label: 'Depth (front to back)', unit: 'mm', help: ''),
  'height_mm': (label: 'Height it can print', unit: 'mm', help: ''),
  'nozzle_mm': (label: 'Nozzle', unit: 'mm', help: 'The size of its hole, usually 0.4.'),
  'max_nozzle_c': (label: 'Hottest the nozzle may get', unit: '°C', help: "From the printer's manual, not from the filament."),
  'max_bed_c': (label: 'Hottest the plate may get', unit: '°C', help: ''),
  'max_speed_mm_s': (label: 'Highest speed', unit: 'mm/s', help: 'Nothing is ever moved faster than this.'),
  'max_acceleration_mm_s2': (label: 'Highest acceleration', unit: 'mm/s²', help: ''),
};

/// What [about] has, by the names of [kMyPrinterRanges].
Map<String, double?> printerNumbers(PrinterDetails about) {
  final box = PlateBounds.of(about.outline);
  return {
    'width_mm': box.width,
    'depth_mm': box.depth,
    'height_mm': about.heightMm,
    'nozzle_mm': about.nozzleMm,
    'max_nozzle_c': about.maxNozzleC,
    'max_bed_c': about.maxBedC,
    'max_speed_mm_s': about.maxSpeedMmS,
    'max_acceleration_mm_s2': about.maxAccelerationMmS2,
  };
}

({bool round, bool zeroInCentre}) plateOf(PrinterDetails about) {
  final middle = PlateBounds.of(about.outline).centre;
  return (round: about.outline.length > 8, zeroInCentre: middle.x.abs() < 1 && middle.y.abs() < 1);
}

/// What a field of the form is called, by its name.
FieldAbout printerField(String name) => _fields[name]!;

/// Changing one of these makes it another machine: the user has to look again.
const Set<String> _toConfirm = {'width_mm', 'depth_mm', 'height_mm', 'max_nozzle_c', 'max_bed_c'};

class MyPrinterForm extends StatefulWidget {
  const MyPrinterForm({super.key, required this.slicer, required this.start, required this.isNew, required this.id});

  final SlicerController slicer;

  /// What to begin with, perhaps out of a file. Null for an empty form.
  final MyPrinter? start;
  final bool isNew;
  final String id;

  @override
  State<MyPrinterForm> createState() => _MyPrinterFormState();
}

class _MyPrinterFormState extends State<MyPrinterForm> {
  late final TextEditingController _name = TextEditingController(text: widget.start?.name ?? '');
  late final Map<String, TextEditingController> _numbers = {
    for (final name in _fields.keys) name: TextEditingController(text: widget.start == null ? '' : formatNumber(widget.start!.numbers[name]!, decimals: 3)),
  };
  late bool _round = widget.start?.round ?? false;
  late bool _centre = widget.start?.zeroInCentre ?? false;

  /// Never taken over, not even from one that is on this device already.
  bool _confirmed = false;

  late String? _base = widget.start?.base;
  PrinterDetails? _about;
  ({String start, String end})? _code;
  String? _problem;
  bool _busy = false;
  int _turn = 0;
  bool _fillLast = false;

  @override
  void initState() {
    super.initState();
    if (_base != null) _load(_base!, fill: false);
  }

  @override
  void dispose() {
    _name.dispose();
    for (final text in _numbers.values) {
      text.dispose();
    }
    super.dispose();
  }

  Future<void> _chooseBase() async {
    final id = await pickPrinter(context, printers: widget.slicer.printers, chosen: _base);
    // Also the same again, when it could not be had.
    if (id != null && mounted && (id != _base || _about == null)) await _load(id, fill: id != _base || _fillLast);
  }

  /// With [fill] its numbers are put into the form, in place of what is there.
  Future<void> _load(String id, {required bool fill}) async {
    final turn = ++_turn;
    _fillLast = fill;
    setState(() {
      _base = id;
      _about = null;
      _code = null;
      _problem = null;
      _confirmed = false;
    });
    try {
      final (about, code) = await (widget.slicer.api.printer(id), widget.slicer.api.printerCode(id)).wait;
      if (!mounted || turn != _turn) return;
      setState(() {
        _about = about;
        _code = code;
        if (fill) _fill(about);
      });
    } on ParallelWaitError catch (e) {
      final why = [(e.errors as (AsyncError?, AsyncError?)).$1, (e.errors as (AsyncError?, AsyncError?)).$2].nonNulls.first.error;
      if (mounted && turn == _turn) setState(() => _problem = '$why');
    }
  }

  void _fill(PrinterDetails about) {
    final (:round, :zeroInCentre) = plateOf(about);
    _round = round;
    _centre = zeroInCentre;
    printerNumbers(about).forEach((name, value) {
      final range = kMyPrinterRanges[name]!;
      _numbers[name]!.text = value == null ? '' : formatNumber(value.clamp(range.low, range.high), decimals: 3);
    });
  }

  void _changed(String name) => setState(() {
        _problem = null;
        if (_toConfirm.contains(name)) _confirmed = false;
      });

  Iterable<String> get _shown => _fields.keys.where((name) => !(_round && name == 'depth_mm'));

  bool get _filledIn => checkProfileName(_name.text) == null && _about != null && _shown.every((name) => NumberField.wrong(kMyPrinterRanges, name, _numbers[name]!.text, required: true) == null);

  Future<void> _save() async {
    final MyPrinter made;
    try {
      final numbers = {for (final name in _shown) name: parseNumber(_numbers[name]!.text)!};
      made = MyPrinter(
        id: widget.id,
        name: _name.text,
        base: _base!,
        baseName: _about!.name,
        round: _round,
        zeroInCentre: _centre,
        confirmed: _confirmed,
        numbers: {...numbers, if (_round) 'depth_mm': numbers['width_mm']!},
      );
    } on FormatException catch (e) {
      return setState(() => _problem = e.message);
    }
    setState(() => _busy = true);
    try {
      await widget.slicer.tryMine(made);
      await widget.slicer.keepMine(made);
      if (mounted) Navigator.of(context).pop<MyProfile>(made);
    } on SlicerApiException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _problem = e.message;
        });
      }
    }
  }

  Widget _field(String name) {
    final value = parseNumber(_numbers[name]!.text), about = _fields[name]!, base = _about == null ? null : printerNumbers(_about!)[name];
    final note = switch (name) {
      'max_nozzle_c' when value != null && value > kLinerC =>
        'Above ${formatNumber(kLinerC)} °C only with an all-metal hot end. A nozzle with a plastic (PTFE) liner is damaged by it, and gives off harmful fumes.',
      'max_nozzle_c' || 'max_bed_c' when value != null && base != null && value > base => 'This is hotter than the printer it is based on may get.',
      _ => null,
    };
    return NumberField(
      name: name,
      about: _round && name == 'width_mm' ? (label: 'Size across', unit: about.unit, help: about.help) : about,
      ranges: kMyPrinterRanges,
      text: _numbers[name]!,
      required: true,
      base: base,
      note: note,
      onChanged: () => _changed(name),
    );
  }

  @override
  Widget build(BuildContext context) {
    final base = widget.slicer.printers.where((p) => p.id == _base).firstOrNull, ready = _about != null, code = _code;
    final small = Theme.of(context).textTheme.bodySmall;
    return ProfileFormFrame(
      title: widget.isNew ? 'A printer of your own' : 'Change ${widget.start!.name}',
      problem: _problem,
      busy: _busy,
      onSave: _filledIn && _confirmed ? _save : null,
      children: [
        ListTile(
          key: const ValueKey('form-base'),
          contentPadding: EdgeInsets.zero,
          title: Text(base == null ? 'Choose the printer most like yours' : 'Based on ${base.name}'),
          subtitle: const Text('Its start and end code, and all else that is not below, stay as they are.'),
          trailing: _base != null && !ready && _problem == null ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.chevron_right),
          onTap: _busy ? null : _chooseBase,
        ),
        if (ready) ...[
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('form-name'),
            controller: _name,
            maxLength: kLongestName,
            decoration: InputDecoration(labelText: 'Name', errorText: _name.text.isEmpty ? null : checkProfileName(_name.text), border: const OutlineInputBorder(), isDense: true),
            onChanged: (_) => setState(() {}),
          ),
          const FormHeading('Size'),
          const SizedBox(height: 8),
          SegmentedButton<bool>(
            key: const ValueKey('form-shape'),
            segments: const [ButtonSegment(value: false, label: Text('Square plate')), ButtonSegment(value: true, label: Text('Round plate'))],
            selected: {_round},
            onSelectionChanged: (to) => setState(() {
              _round = to.single;
              _confirmed = false;
            }),
          ),
          for (final name in _shown.take(_round ? 2 : 3)) _field(name),
          const SizedBox(height: 16),
          Text('Where X0 Y0 is', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 4),
          SegmentedButton<bool>(
            key: const ValueKey('form-zero'),
            segments: const [ButtonSegment(value: false, label: Text('Front left corner')), ButtonSegment(value: true, label: Text('Middle of the plate'))],
            selected: {_centre},
            onSelectionChanged: (to) => setState(() {
              _centre = to.single;
              _confirmed = false;
            }),
          ),
          const FormHeading('Nozzle, heat and speed'),
          for (final name in _shown.skip(_round ? 2 : 3)) _field(name),
          const SizedBox(height: 16),
          ExpansionTile(
            key: const ValueKey('form-code'),
            tilePadding: EdgeInsets.zero,
            title: const Text('Start and end code'),
            subtitle: const Text("The base printer's own. It can be read here, not changed."),
            children: [
              if (code != null)
                for (final (title, text) in [('Before the print', code.start), ('After the print', code.end)]) ...[
                  Align(alignment: Alignment.centerLeft, child: Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Text(title, style: Theme.of(context).textTheme.labelLarge))),
                  Container(
                    key: ValueKey('code-$title'),
                    height: 160,
                    width: double.infinity,
                    padding: const EdgeInsets.all(8),
                    color: Theme.of(context).colorScheme.surfaceContainerHigh,
                    child: SingleChildScrollView(child: SelectableText(text.trim().isEmpty ? 'Nothing.' : text, style: small?.copyWith(fontFamily: 'monospace'))),
                  ),
                ],
            ],
          ),
          Text(
            'It was written for the base printer. Every file is checked, and is refused if this code would move beyond your plate. It cannot be checked for everything: stay with the first print.',
            style: small,
          ),
          const SizedBox(height: 8),
          CheckboxListTile(
            key: const ValueKey('form-confirm'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: _confirmed,
            onChanged: _filledIn ? (on) => setState(() => _confirmed = on ?? false) : null,
            title: const Text('I have checked the size and the highest temperatures against my own printer.'),
          ),
        ],
      ],
    );
  }
}
