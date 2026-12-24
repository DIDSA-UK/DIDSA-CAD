/// Changing one setting: the question asked for each, and how its value is written.
library;

import 'package:material_ui/material_ui.dart';

import 'setting_table.dart';
import 'slicer_api.dart';
import 'slicer_controller.dart';
import 'slicer_format.dart';
import 'slicer_pickers.dart';

/// "210 °C", "15%", "1.26 mm", "Gyroid".
String settingText(SlicerController slicer, String name) => valueText(slicer, name, slicer.setting(name));

String valueText(SlicerController slicer, String name, Object? value) {
  final about = aboutSetting(name);
  if (value is num) {
    if (name == SettingName.walls) return '${formatNumber(wallsToMm(value.round(), slicer.wallLineMm))} mm';
    final unit = about?.unit ?? '';
    return '${formatNumber(value)}${unit.isEmpty || unit == '%' || unit == '°' ? '' : ' '}$unit';
  }
  return switch ((name, value)) {
    (SettingName.supports || SettingName.bedGrip, 'on') => 'On',
    (SettingName.supports || SettingName.bedGrip, 'off') => 'Off',
    (SettingName.bedGrip, _) => 'Auto',
    _ => about?.words.where((w) => w.value == value).firstOrNull?.label ?? '$value'.replaceAll('_', ' '),
  };
}

/// Asks for a new value for [name], and puts it in.
Future<void> editSetting(BuildContext context, SlicerController slicer, String name) async {
  final line = slicer.wallLineMm;
  switch (name) {
    case SettingName.supports:
      final word = await pickWord(context, title: 'Supports', chosen: '${slicer.setting(name)}', words: const [
        (value: 'off', label: 'Off', help: 'Quicker, less plastic, nothing to break off.'),
        (value: 'on', label: 'On', help: 'Prints pillars under anything that would hang in the air. You break them off afterwards.'),
      ]);
      if (word != null) slicer.setSetting(name, word);
    case SettingName.bedGrip:
      final word = await pickWord(context, title: 'Bed grip', chosen: '${slicer.setting(name)}', words: const [
        (value: 'off', label: 'Off', help: 'Nothing round the part.'),
        (value: 'auto', label: 'Auto', help: 'Adds a thin rim when the part looks likely to come loose.'),
        (value: 'on', label: 'On', help: 'Always prints a thin rim round the part, to hold it down. You peel it off afterwards.'),
      ]);
      if (word != null) slicer.setSetting(name, word);
    case SettingName.walls:
      await _editNumber(
        context,
        slicer,
        name,
        title: 'Wall thickness',
        unit: 'mm',
        help: 'How thick the outside of the part is. Thicker is stronger and slower.',
        value: wallsToMm(slicer.number(name).round(), line),
        usual: wallsToMm((slicer.defaultFor(name) as num? ?? 0).round(), line),
        check: (mm) => mm < line / 2 || mm > line * 10.5 ? 'Choose from ${formatNumber(line)} to ${formatNumber(line * 10)} mm.' : null,
        note: (mm) {
          final walls = mmToWalls(mm, line);
          return 'The nozzle lays lines ${formatNumber(line, decimals: 3)} mm wide, so this is $walls ${walls == 1 ? 'line' : 'lines'}: ${formatNumber(wallsToMm(walls, line))} mm.';
        },
        convert: (mm) => mmToWalls(mm, line),
      );
    case SettingName.nozzle:
      final filament = slicer.filament;
      final range = filament == null ? null : nozzleRange(filament);
      await _editNumber(
        context,
        slicer,
        name,
        title: 'Nozzle temperature',
        unit: '°C',
        help: range == null ? 'How hot the plastic is melted.' : 'How hot the plastic is melted. For this filament: $range.',
        note: (c) => range != null && (c < filament!.nozzleLowC! || c > filament.nozzleHighC!) ? 'Outside what this filament is meant for ($range).' : null,
      );
    case SettingName.bed:
      await _editNumber(context, slicer, name, title: 'Plate temperature', unit: '°C', help: 'How warm the plate is kept, so that the part sticks to it.');
    case SettingName.speed:
      await _editNumber(context, slicer, name, title: 'Speed', unit: 'mm/s', help: 'How fast the inside is printed. The outside goes slower, in proportion. The first layer keeps its own speed.');
    case SettingName.infill:
      await _editNumber(context, slicer, name, title: 'Infill', unit: '%', help: 'How much of the inside is plastic. 15% suits most parts; more is stronger, slower and heavier.');
    case SettingName.layerHeight:
      await _editNumber(
        context,
        slicer,
        name,
        title: 'Layer height',
        unit: 'mm',
        help: 'Thin layers look better and take longer. Choose one of the settings made for this printer, or type your own height.',
        qualities: slicer.offline == null ? slicer.printer?.qualities ?? const [] : const [],
        quality: slicer.quality?.id,
      );
    default:
      await _editOther(context, slicer, name);
  }
}

Future<void> _editNumber(
  BuildContext context,
  SlicerController slicer,
  String name, {
  required String title,
  required String unit,
  required String help,
  double? value,
  double? usual,
  String? Function(double)? check,
  String? Function(double)? note,
  Object Function(double)? convert,
  List<PrintQuality> qualities = const [],
  String? quality,
  bool signed = false,
}) async {
  final answer = await editNumber(
    context,
    title: title,
    unit: unit,
    help: help,
    value: value ?? slicer.number(name),
    usual: usual ?? (slicer.defaultFor(name) as num?)?.toDouble(),
    changed: slicer.isChanged(name),
    check: check ?? (v) => slicer.checkSetting(name, v),
    note: note,
    convert: convert,
    qualities: qualities,
    quality: quality,
    signed: signed,
  );
  if (answer == null) return;
  if (answer.quality case final chosen?) return slicer.chooseQuality(chosen);
  if (answer.value case final typed?) return slicer.setSetting(name, typed);
  slicer.resetSetting(name);
}

/// One beyond the usual eight: asked as `setting_table.dart` has it.
Future<void> _editOther(BuildContext context, SlicerController slicer, String name) async {
  final about = aboutSetting(name), offered = slicer.offeredFor(name);
  if (about == null || offered == null) return;
  final usual = slicer.defaultFor(name), leader = about.follows == null ? null : aboutSetting(about.follows!);
  if (offered.choices case final choices?) {
    final word = await pickWord(context, title: about.label, about: about.helpInFull, chosen: '${slicer.setting(name)}', words: [
      for (final word in about.words)
        if (choices.contains(word.value)) (value: word.value, label: word.value == usual ? '${word.label} (usual)' : word.label, help: word.help),
    ]);
    if (word != null) slicer.setSetting(name, word);
    return;
  }
  await _editNumber(
    context,
    slicer,
    name,
    title: about.label,
    unit: about.unit,
    help: [about.helpInFull, if (leader != null) 'Follows ${leader.label.toLowerCase()} until you set it here.'].join(' '),
    signed: offered.low! < 0,
    convert: about.whole ? (v) => v.round() : null,
  );
}
