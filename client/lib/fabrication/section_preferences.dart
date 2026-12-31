import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'fabrication_state.dart';

/// The sections used last and the favourites, kept in the app's preferences.
class SectionPreferences {
  SectionPreferences._(this._prefs, this.recent, this.favourites);

  static const String recentKey = 'fabrication_recent_sections';
  static const String favouritesKey = 'fabrication_favourite_sections';
  static const int mostRecent = 8;

  static Future<SectionPreferences> load() async {
    final prefs = await SharedPreferences.getInstance();
    return SectionPreferences._(prefs, _read(prefs, recentKey), _read(prefs, favouritesKey));
  }

  final SharedPreferences _prefs;

  /// The last one first.
  List<SectionChoice> recent;
  List<SectionChoice> favourites;

  SectionChoice? get last => recent.firstOrNull;

  static List<SectionChoice> _read(SharedPreferences prefs, String key) {
    try {
      return [for (final c in jsonDecode(prefs.getString(key) ?? '[]') as List) SectionChoice.fromJson(c as Map<String, dynamic>)];
    } catch (_) {
      return []; // Written by another version, or damaged: not worth a word.
    }
  }

  Future<void> _write(String key, List<SectionChoice> choices) =>
      _prefs.setString(key, jsonEncode([for (final c in choices) c.toJson()]));

  Future<void> used(SectionChoice choice) {
    recent = [choice, ...recent.where((c) => c != choice)].take(mostRecent).toList();
    return _write(recentKey, recent);
  }

  bool isFavourite(SectionChoice choice) => favourites.contains(choice);

  Future<void> setFavourite(SectionChoice choice, bool on) {
    favourites = [...favourites.where((c) => c != choice), if (on) choice];
    return _write(favouritesKey, favourites);
  }
}
