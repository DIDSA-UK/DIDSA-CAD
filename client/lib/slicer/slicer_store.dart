/// What the slicer remembers on this device: the last printer, filament and settings, the user's own printers and filaments, filament prices,
/// and what has been printed before.
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'my_profiles.dart';

class SlicerChoice {
  const SlicerChoice({this.printer, this.printerName, this.filament, this.quality, this.changed = const {}, this.rung = 0, this.matters});

  final String? printer;

  /// For saying which it was where nobody knows its id.
  final String? printerName;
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
  static const offlineChoiceKey = 'slicer_offline_choice';
  static const pricesKey = 'slicer_filament_prices';
  static const currencyKey = 'slicer_currency';
  static const savedKey = 'slicer_saved_with';
  static const printKey = 'slicer_open_print';
  static const ownPrintersKey = 'slicer_my_printers';
  static const ownFilamentsKey = 'slicer_my_filaments';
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

  /// What was chosen last with the server's slicer, and with the app's own: neither knows the other's printers.
  SlicerChoice get choice => _choice(choiceKey);
  SlicerChoice get offlineChoice => _choice(offlineChoiceKey);

  SlicerChoice _choice(String key) {
    final json = _map(key);
    String? text(String key) => json[key] is String ? json[key] as String : null;
    final changed = json['changed'];
    return SlicerChoice(
      printer: text('printer'),
      printerName: text('printer_name'),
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

  Future<void> setChoice(SlicerChoice value, {bool offline = false}) async => _prefs?.setString(
        offline ? offlineChoiceKey : choiceKey,
        jsonEncode({'printer': value.printer, 'printer_name': value.printerName, 'filament': value.filament, 'quality': value.quality, 'changed': value.changed, 'rung': value.rung, 'matters': value.matters}),
      );

  /// The saved print to come back to, or null for an empty plate.
  String? get openPrint => _prefs?.getString(printKey);

  Future<void> setOpenPrint(String? id) async {
    if (id == openPrint) return;
    await (id == null ? _prefs?.remove(printKey) : _prefs?.setString(printKey, id));
  }

  /// The user's own, in the order they were made.
  List<MyPrinter> get myPrinters => _mine(ownPrintersKey, MyPrinter.fromJson).$1;
  List<MyFilament> get myFilaments => _mine(ownFilamentsKey, MyFilament.fromJson).$1;

  /// And the lines that cannot be read, or that say what no printer may do: never used, but not thrown away.
  (List<T>, List<String>) _mine<T extends MyProfile>(String key, T Function(Map<String, dynamic>) read) {
    final all = <T>[], others = <String>[];
    for (final line in _prefs?.getStringList(key) ?? const <String>[]) {
      try {
        all.add(read(jsonDecode(line) as Map<String, dynamic>));
      } catch (_) {
        others.add(line);
      }
    }
    return (all, others);
  }

  Future<void> _setMine<T extends MyProfile>(String key, T Function(Map<String, dynamic>) read, List<T> Function(List<T>) change) async {
    final (all, others) = _mine(key, read);
    await _prefs?.setStringList(key, [for (final one in change(all)) jsonEncode(one.toJson()), ...others]);
  }

  static List<T> _with<T extends MyProfile>(List<T> all, T one) => all.any((o) => o.id == one.id) ? [for (final o in all) o.id == one.id ? one : o] : [...all, one];

  /// Adds it, or puts it in the place of the one with the same id.
  Future<void> keepMine(MyProfile one) => switch (one) {
        MyPrinter() => _setMine(ownPrintersKey, MyPrinter.fromJson, (all) => _with(all, one)),
        MyFilament() => _setMine(ownFilamentsKey, MyFilament.fromJson, (all) => _with(all, one)),
      };

  Future<void> dropMine(MyProfile one) => switch (one) {
        MyPrinter() => _setMine(ownPrintersKey, MyPrinter.fromJson, (all) => [...all.where((o) => o.id != one.id)]),
        MyFilament() => _setMine(ownFilamentsKey, MyFilament.fromJson, (all) => [...all.where((o) => o.id != one.id)]),
      };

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
