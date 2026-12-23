/// Printers and filaments of the user's own: one of the server's, by its id, with numbers of the user's. No drawing, no network, no storage.
///
/// They come from a form, from this device, from a saved print and from a file somebody sent, and every way in goes through the same checks
/// here: only the fields below, only numbers inside their ranges, and nothing hotter than [kHardestNozzleC] and [kHardestBedC]. The server
/// checks all of it again. Nothing here can hold a program: start and end code is always the base printer's.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show mapEquals;

import 'slicer_format.dart' show formatNumber;

/// Nothing is ever hotter, whatever a printer or a file says. The server has its own copy of these (`limits.py`), and goes by that.
const double kHardestNozzleC = 300;
const double kHardestBedC = 120;

/// Above this a nozzle with a plastic liner gives off harmful fumes: only for an all-metal hot end.
const double kLinerC = 260;

typedef NumberRange = ({double low, double high});

/// The names are the API's. Millimetres, °C, mm/s and mm/s².
const Map<String, NumberRange> kMyPrinterRanges = {
  'width_mm': (low: 50, high: 1000),
  'depth_mm': (low: 50, high: 1000),
  'height_mm': (low: 50, high: 1000),
  'nozzle_mm': (low: 0.1, high: 1.2),
  'max_nozzle_c': (low: 150, high: kHardestNozzleC),
  'max_bed_c': (low: 0, high: kHardestBedC),
  'max_speed_mm_s': (low: 10, high: 1000),
  'max_acceleration_mm_s2': (low: 50, high: 50000),
};

const Map<String, NumberRange> kMyFilamentRanges = {
  'nozzle_c': (low: 150, high: kHardestNozzleC),
  'first_layer_nozzle_c': (low: 150, high: kHardestNozzleC),
  'bed_c': (low: 0, high: kHardestBedC),
  'first_layer_bed_c': (low: 0, high: kHardestBedC),
  'nozzle_low_c': (low: 150, high: kHardestNozzleC),
  'nozzle_high_c': (low: 150, high: kHardestNozzleC),
  'density_g_cm3': (low: 0.5, high: 10),
  'max_flow_mm3_s': (low: 0.5, high: 100),
  'flow_percent': (low: 70, high: 130),
  'fan_percent': (low: 0, high: 100),
  'fan_low_percent': (low: 0, high: 100),
  'bridge_fan_percent': (low: 0, high: 100),
  'fan_off_layers': (low: 0, high: 100),
  'layer_time_s': (low: 0, high: 300),
  'retraction_mm': (low: 0, high: 15),
  'retraction_speed_mm_s': (low: 1, high: 200),
  'lift_mm': (low: 0, high: 5),
};

/// Counted, not measured.
const Set<String> kWholeNumbers = {'fan_off_layers'};

const int kLongestName = 60;

/// Why [value] cannot be used for [name], or null.
String? checkProfileNumber(Map<String, NumberRange> ranges, String name, double value) {
  final range = ranges[name]!;
  if (!value.isFinite) return 'Type a number.';
  if (value < range.low || value > range.high) return 'Choose from ${formatNumber(range.low)} to ${formatNumber(range.high)}.';
  if (kWholeNumbers.contains(name) && value != value.roundToDouble()) return 'Choose a whole number.';
  return null;
}

// Control characters, and those that turn or hide the text round them.
final RegExp hiddenSigns = RegExp('[\\x00-\\x1f\\x7f-\\x9f\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]');

/// Why [name] cannot be used, or null. It is shown, saved and sent in files: an address in it would go along.
String? checkProfileName(String name) {
  final tidy = name.trim();
  if (tidy.isEmpty) return 'Give it a name.';
  if (tidy.length > kLongestName) return 'Use $kLongestName letters at most.';
  if (hiddenSigns.hasMatch(tidy)) return 'Use only letters, digits and signs that can be seen.';
  if (tidy.contains('://')) return "An address can't be a name.";
  return null;
}

final RegExp _baseId = RegExp(r'^[A-Za-z0-9._-]{1,160}$');
final RegExp _ownId = RegExp(r'^my-[0-9a-z]{1,40}$');

final math.Random _random = math.Random.secure();

String newOwnId() => 'my-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}${_random.nextInt(1 << 30).toRadixString(36)}';

bool isOwnId(String id) => _ownId.hasMatch(id);

/// What a printer and a filament of the user's own have in common.
sealed class MyProfile {
  MyProfile({required this.id, required String name, required this.base, required this.baseName}) : name = name.trim() {
    final wrong = checkProfileName(name);
    if (wrong != null) throw FormatException(wrong);
    if (!_ownId.hasMatch(id)) throw const FormatException('It has no id of ours.');
    if (!_baseId.hasMatch(base)) throw const FormatException('It does not say what it is based on.');
  }

  /// Only for this device.
  final String id;
  final String name;

  /// The server's id of what it is based on, and its name there.
  final String base;
  final String baseName;

  /// What the user gave, by the server's names.
  Map<String, double> get numbers;

  /// As the server takes it. It never learns the name.
  Map<String, Object> toOrder();

  /// As this device keeps it, alone and in a saved print.
  Map<String, Object> toJson() => {'id': id, 'name': name, 'base_name': baseName, ...toOrder()};

  Map<String, Object> _inFile();

  /// As a file to give to somebody.
  String toFile() => const JsonEncoder.withIndent('  ').convert({_kindField: _kind, 'version': _version, 'name': name, ..._inFile()});

  String get _kind;

  /// Whether it is just the same, name and all.
  static bool same(MyProfile? a, MyProfile? b) => a == null || b == null ? a == b : mapEquals(a.toJson(), b.toJson());
}

class MyPrinter extends MyProfile {
  /// Throws a [FormatException], in words for the user, for anything outside the ranges.
  MyPrinter({
    required super.id,
    required super.name,
    required super.base,
    super.baseName = '',
    this.round = false,
    this.zeroInCentre = false,
    this.confirmed = false,
    required Map<String, double> numbers,
  }) : numbers = Map.unmodifiable(_checked(numbers, kMyPrinterRanges, all: true)) {
    if (round && numbers['width_mm'] != numbers['depth_mm']) throw const FormatException('A round plate has one size across.');
  }

  factory MyPrinter.fromJson(Map<String, dynamic> json) {
    final made = MyPrinter._read(json, more: const {'id', 'base_name', 'confirmed'}, id: _text(json, 'id'), baseName: _text(json, 'base_name'), confirmed: json['confirmed'] == true);
    if (!made.confirmed) throw const FormatException('Nobody has confirmed this printer.');
    return made;
  }

  factory MyPrinter._read(Map<String, dynamic> json, {required Set<String> more, required String id, required String baseName, required bool confirmed}) {
    _onlyKnown(json, {'name', 'base', 'shape', 'zero', ...kMyPrinterRanges.keys, ...more});
    return MyPrinter(
      id: id,
      name: _text(json, 'name'),
      base: _text(json, 'base'),
      baseName: baseName,
      round: _oneOf(json, 'shape', const ['rectangle', 'round']) == 'round',
      zeroInCentre: _oneOf(json, 'zero', const ['corner', 'centre']) == 'centre',
      confirmed: confirmed,
      numbers: _numbers(json, kMyPrinterRanges),
    );
  }

  /// A round plate, its width and depth both the size across.
  final bool round;

  /// Where x and y are 0: in the middle of the plate, or in its front left corner.
  final bool zeroInCentre;

  /// The user has said that the size and the highest temperatures are right. The server refuses it without, and a file never brings it along.
  final bool confirmed;

  /// All of [kMyPrinterRanges].
  @override
  final Map<String, double> numbers;

  double get nozzleMm => numbers['nozzle_mm']!;

  @override
  Map<String, Object> _inFile() => {'base': base, 'shape': round ? 'round' : 'rectangle', 'zero': zeroInCentre ? 'centre' : 'corner', ...numbers};

  @override
  Map<String, Object> toOrder() => {..._inFile(), 'confirmed': confirmed};

  @override
  String get _kind => 'printer';
}

class MyFilament extends MyProfile {
  MyFilament({required super.id, required super.name, required super.base, super.baseName = '', required Map<String, double> numbers})
      : numbers = Map.unmodifiable(_checked(numbers, kMyFilamentRanges, all: false)) {
    if ((numbers['nozzle_low_c'] ?? 0) > (numbers['nozzle_high_c'] ?? double.infinity)) throw const FormatException('Its lowest nozzle temperature is above its highest.');
    if ((numbers['fan_low_percent'] ?? 0) > (numbers['fan_percent'] ?? 100)) throw const FormatException('The fan on slow layers cannot be faster than on quick ones.');
  }

  factory MyFilament.fromJson(Map<String, dynamic> json) => MyFilament._read(json, more: const {'id', 'base_name'}, id: _text(json, 'id'), baseName: _text(json, 'base_name'));

  factory MyFilament._read(Map<String, dynamic> json, {required Set<String> more, required String id, required String baseName}) {
    _onlyKnown(json, {'name', 'base', ...kMyFilamentRanges.keys, ...more});
    return MyFilament(id: id, name: _text(json, 'name'), base: _text(json, 'base'), baseName: baseName, numbers: _numbers(json, kMyFilamentRanges));
  }

  /// Any of [kMyFilamentRanges]. The rest is as the base has it.
  @override
  final Map<String, double> numbers;

  @override
  Map<String, Object> _inFile() => {'base': base, ...numbers};

  @override
  Map<String, Object> toOrder() => _inFile();

  @override
  String get _kind => 'filament';
}

// ------------------------------------------------------------------------------------------------ files

const String _kindField = 'didsa_slicer';
const int _version = 1;

/// A file is a few hundred bytes. Anything much larger is something else.
const int kMostProfileBytes = 20 * 1024;

/// Reads what [MyProfile.toFile] wrote, or what somebody says it did. It gets [id], and a printer still has to be confirmed. Throws a
/// [FormatException] that can be shown.
MyProfile readProfileFile(String text, {required String id}) {
  const notOurs = FormatException('This is not a printer or filament file of this app.');
  if (text.length > kMostProfileBytes) throw notOurs;
  final Object? json;
  try {
    json = jsonDecode(text);
  } on FormatException {
    throw notOurs;
  }
  if (json is! Map<String, dynamic> || !const {'printer', 'filament'}.contains(json[_kindField])) throw notOurs;
  if (json['version'] != _version) throw const FormatException('This file is from a newer version of the app. Update this one to open it.');
  const about = {_kindField, 'version'};
  return json[_kindField] == 'printer'
      ? MyPrinter._read(json, more: about, id: id, baseName: '', confirmed: false)
      : MyFilament._read(json, more: about, id: id, baseName: '');
}

// ------------------------------------------------------------------------------------------------ checks

String _called(String name) => name.replaceFirst(RegExp(r'_(mm|c|mm_s|mm_s2|mm3_s|g_cm3|percent|s)$'), '').replaceAll('_', ' ');
String _short(String text) => text.length > 40 ? '${text.substring(0, 40)}…' : text;

void _onlyKnown(Map<String, dynamic> json, Set<String> known) {
  for (final name in json.keys) {
    if (!known.contains(name)) throw FormatException('It has something in it that this app does not know: ${_short(name)}.');
  }
}

String _text(Map<String, dynamic> json, String name) => switch (json[name]) { final String s => s, _ => throw FormatException('It does not say its ${_called(name)}.') };

String _oneOf(Map<String, dynamic> json, String name, List<String> words) {
  final said = _text(json, name);
  return words.contains(said) ? said : throw FormatException('Its ${_called(name)} must be ${words.join(' or ')}.');
}

Map<String, double> _numbers(Map<String, dynamic> json, Map<String, NumberRange> ranges) => {
      for (final name in ranges.keys)
        if (json.containsKey(name)) name: switch (json[name]) { final num n => n.toDouble(), _ => throw FormatException('Its ${_called(name)} is not a number.') },
    };

Map<String, double> _checked(Map<String, double> numbers, Map<String, NumberRange> ranges, {required bool all}) {
  for (final MapEntry(key: name, :value) in numbers.entries) {
    if (!ranges.containsKey(name)) throw FormatException('It has something in it that this app does not know: ${_short(name)}.');
    final wrong = checkProfileNumber(ranges, name, value);
    if (wrong != null) throw FormatException('Its ${_called(name)} is ${formatNumber(value)}. $wrong');
  }
  if (all) {
    for (final name in ranges.keys) {
      if (!numbers.containsKey(name)) throw FormatException('It does not say its ${_called(name)}.');
    }
  }
  return numbers;
}
