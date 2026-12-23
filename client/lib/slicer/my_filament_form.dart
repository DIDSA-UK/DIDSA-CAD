/// A filament of the user's own: one of the chosen printer's to start from, and whatever is different. What is left empty stays as it is there.
library;

import 'package:material_ui/material_ui.dart';

import 'my_form_parts.dart';
import 'my_profiles.dart';
import 'setting_table.dart';
import 'slicer_api.dart';
import 'slicer_controller.dart';
import 'slicer_format.dart';
import 'slicer_pickers.dart';

const Map<String, FieldAbout> _heat = {
  'nozzle_c': (label: 'Nozzle temperature', unit: '°C', help: ''),
  'first_layer_nozzle_c': (label: 'Nozzle, first layer', unit: '°C', help: ''),
  'nozzle_low_c': (label: 'Coldest it is meant for', unit: '°C', help: 'On the label of the spool. Used for warnings only.'),
  'nozzle_high_c': (label: 'Hottest it is meant for', unit: '°C', help: ''),
  'bed_c': (label: 'Plate temperature', unit: '°C', help: ''),
  'first_layer_bed_c': (label: 'Plate, first layer', unit: '°C', help: ''),
};

const Map<String, FieldAbout> _plastic = {
  'density_g_cm3': (label: 'Density', unit: 'g/cm³', help: 'For the weight and the cost.'),
  'max_flow_mm3_s': (label: 'Most that melts in a second', unit: 'mm³/s', help: 'The slicer never asks for more.'),
};

/// What [base] has, by the names of [kMyFilamentRanges]. [all] is what the server says it comes to.
Map<String, double> filamentNumbers(Filament? base, [SlicerDefaults? all]) => {
      if (base?.nozzleLowC case final low?) 'nozzle_low_c': low,
      if (base?.nozzleHighC case final high?) 'nozzle_high_c': high,
      if (all != null)
        for (final MapEntry(key: name, :value) in {...all.settings, for (final e in all.more.entries) e.key: e.value.value, 'density_g_cm3': all.filamentGCm3, if (all.maxFlowMm3S case final most?) 'max_flow_mm3_s': most}.entries)
          if (kMyFilamentRanges.containsKey(name) && value is num) name: value.toDouble(),
    };

/// What a field of the form is called, by its name.
FieldAbout filamentField(String name) {
  final about = _heat[name] ?? _plastic[name];
  if (about != null) return about;
  final setting = aboutSetting(name)!;
  return (label: setting.label, unit: setting.unit, help: setting.help);
}

class MyFilamentForm extends StatefulWidget {
  const MyFilamentForm({super.key, required this.slicer, required this.start, required this.isNew, required this.id});

  final SlicerController slicer;

  /// What to begin with, perhaps out of a file. Null for an empty form.
  final MyFilament? start;
  final bool isNew;
  final String id;

  @override
  State<MyFilamentForm> createState() => _MyFilamentFormState();
}

class _MyFilamentFormState extends State<MyFilamentForm> {
  late final TextEditingController _name = TextEditingController(text: widget.start?.name ?? '');
  late final Map<String, TextEditingController> _numbers = {
    for (final name in kMyFilamentRanges.keys)
      name: TextEditingController(text: switch (widget.start?.numbers[name]) { final double n => formatNumber(n, decimals: 3), null => '' }),
  };
  late String? _base = widget.start?.base;

  /// What the base has, as far as the server says.
  Map<String, double> _usual = const {};
  String? _problem;
  bool _busy = false;
  int _turn = 0;

  Iterable<Filament> get _theirs => widget.slicer.filaments.where((f) => f.own == null);

  @override
  void initState() {
    super.initState();
    if (_base != null) _load(_base!);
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
    final id = await pickFilament(context, filaments: [..._theirs], chosen: _base);
    if (id != null && id != _base && mounted) await _load(id);
  }

  Future<void> _load(String id) async {
    final turn = ++_turn, base = _theirs.where((f) => f.id == id).firstOrNull, printer = widget.slicer.printer, quality = widget.slicer.quality;
    setState(() {
      _base = id;
      _problem = null;
      _usual = filamentNumbers(base);
    });
    if (printer == null || quality == null) return;
    try {
      final all = await widget.slicer.api.defaults(printer: printer.sent, filament: id, quality: quality.id);
      if (!mounted || turn != _turn) return;
      setState(() => _usual = filamentNumbers(base, all));
    } on SlicerApiException {
      // Only what stands beside the fields: they can be filled in without.
    }
  }

  bool get _filledIn => _base != null && checkProfileName(_name.text) == null && _numbers.entries.every((e) => NumberField.wrong(kMyFilamentRanges, e.key, e.value.text, required: false) == null);

  Future<void> _save() async {
    final MyFilament made;
    try {
      made = MyFilament(
        id: widget.id,
        name: _name.text,
        base: _base!,
        baseName: _theirs.where((f) => f.id == _base).firstOrNull?.name ?? widget.start?.baseName ?? '',
        numbers: {for (final e in _numbers.entries) if (e.value.text.trim().isNotEmpty) e.key: parseNumber(e.value.text)!},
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

  Widget _field(String name, FieldAbout about) {
    final value = parseNumber(_numbers[name]!.text), printer = widget.slicer.printer;
    final most = name.contains('bed') ? printer?.maxBedC : printer?.maxNozzleC;
    return NumberField(
      name: name,
      about: about,
      ranges: kMyFilamentRanges,
      text: _numbers[name]!,
      base: _usual[name],
      note: _heat.containsKey(name) && value != null && most != null && value > most ? 'Hotter than ${printer!.name} may get (${formatNumber(most)} °C).' : null,
      onChanged: () => setState(() => _problem = null),
    );
  }

  @override
  Widget build(BuildContext context) {
    final base = _theirs.where((f) => f.id == _base).firstOrNull;
    return ProfileFormFrame(
      title: widget.isNew ? 'A filament of your own' : 'Change ${widget.start!.name}',
      problem: _problem,
      busy: _busy,
      onSave: _filledIn ? _save : null,
      children: [
        ListTile(
          key: const ValueKey('form-base'),
          contentPadding: EdgeInsets.zero,
          title: Text(base == null ? 'Choose the filament most like yours' : 'Based on ${base.name}'),
          subtitle: const Text('What you leave empty below stays as it is there.'),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy ? null : _chooseBase,
        ),
        if (_base != null) ...[
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('form-name'),
            controller: _name,
            maxLength: kLongestName,
            decoration: InputDecoration(labelText: 'Name', errorText: _name.text.isEmpty ? null : checkProfileName(_name.text), border: const OutlineInputBorder(), isDense: true),
            onChanged: (_) => setState(() {}),
          ),
          const FormHeading('Heat'),
          for (final e in _heat.entries) _field(e.key, e.value),
          const FormHeading('The plastic'),
          for (final e in _plastic.entries) _field(e.key, e.value),
          const FormHeading('Fan, flow and pulling back'),
          for (final about in kSettingTable)
            if (kMyFilamentRanges.containsKey(about.name) && !_heat.containsKey(about.name)) _field(about.name, filamentField(about.name)),
        ],
      ],
    );
  }
}
