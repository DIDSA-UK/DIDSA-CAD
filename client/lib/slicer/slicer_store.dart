/// What the slicer remembers on this device: the last printer, filament and settings, filament prices, and what has been printed before.
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

class SlicerChoice {
  const SlicerChoice({this.printer, this.filament, this.quality, this.changed = const {}, this.rung = 0, this.matters});

  final String? printer;
  final String? filament;
  final String? quality;

  /// Only the settings the user changed by hand: the rest follow the server's profiles, and the time slider.
  final Map<String, Object> changed;

  /// Where the time slider stands, and the name of what matters most (`time_ladder.dart`).
  final int rung;
  final String? matters;
}

class SlicerStore {
  static const choiceKey = 'slicer_choice';
  static const pricesKey = 'slicer_filament_prices';
  static const currencyKey = 'slicer_currency';
  static const savedKey = 'slicer_saved_with';
  static const printKey = 'slicer_open_print';
  static const defaultCurrency = '£';

  SharedPreferences? _prefs;

  Future<void> load() async => _prefs = await SharedPreferences.getInstance();

  Map<String, dynamic> _map(String key) {
    try {
      final value = jsonDecode(_prefs?.getString(key) ?? '{}');
      return value is Map<String, dynamic> ? value : const {};
    } on FormatException {
      return const {};
    }
  }

  SlicerChoice get choice {
    final json = _map(choiceKey);
    String? text(String key) => json[key] is String ? json[key] as String : null;
    final changed = json['changed'];
    return SlicerChoice(
      printer: text('printer'),
      filament: text('filament'),
      quality: text('quality'),
      changed: {
        if (changed is Map<String, dynamic>)
          for (final e in changed.entries)
            if (e.value is num || e.value is String) e.key: e.value as Object,
      },
      rung: json['rung'] is int ? json['rung'] as int : 0,
      matters: text('matters'),
    );
  }

  Future<void> setChoice(SlicerChoice value) async => _prefs?.setString(
        choiceKey,
        jsonEncode({'printer': value.printer, 'filament': value.filament, 'quality': value.quality, 'changed': value.changed, 'rung': value.rung, 'matters': value.matters}),
      );

  /// The saved print to come back to, or null for an empty plate.
  String? get openPrint => _prefs?.getString(printKey);

  Future<void> setOpenPrint(String? id) async {
    if (id == openPrint) return;
    await (id == null ? _prefs?.remove(printKey) : _prefs?.setString(printKey, id));
  }

  /// The price of a kilogram, or null when it is not known. [wasAsked] is true once the user has answered, even with "not now".
  double? price(String filament) => (_map(pricesKey)[filament] as num?)?.toDouble();
  bool wasAsked(String filament) => _map(pricesKey).containsKey(filament);

  Future<void> setPrice(String filament, double? value) async => _prefs?.setString(pricesKey, jsonEncode({..._map(pricesKey), filament: value}));

  String get currency => _prefs?.getString(currencyKey) ?? defaultCurrency;
  Future<void> setCurrency(String value) async => _prefs?.setString(currencyKey, value);

  /// Whether a file was saved for this printer and filament before.
  bool usedBefore(String printer, String filament) => _prefs?.getStringList(savedKey)?.contains('$printer $filament') ?? false;

  Future<void> setUsed(String printer, String filament) async {
    if (usedBefore(printer, filament)) return;
    await _prefs?.setStringList(savedKey, [...?_prefs?.getStringList(savedKey), '$printer $filament']);
  }
}
