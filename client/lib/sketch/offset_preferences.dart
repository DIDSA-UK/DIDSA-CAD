import 'package:shared_preferences/shared_preferences.dart';

/// Bug report 2026-12-16 W1 (linked offset): the Offset tool's "Linked" switch, remembered between uses and between runs of the app. On by default:
/// an offset stays tied to its source by one editable distance unless the user turns it off. The same load-then-read-getters pattern as
/// [ControlsPreferences]; [load] runs when a sketch screen opens.
class OffsetPreferences {
  OffsetPreferences._();

  static const String linkedPrefKey = 'sketch_offset_linked';
  static const bool defaultLinked = true;

  static bool _linked = defaultLinked;

  /// Whether the next offset is linked to its source.
  static bool get linked => _linked;

  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _linked = prefs.getBool(linkedPrefKey) ?? defaultLinked;
  }

  /// Takes effect at once (the next offset reads [linked]); the store write follows.
  static Future<void> setLinked(bool value) async {
    _linked = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(linkedPrefKey, value);
  }

  /// Back to the default, for tests.
  static void resetForTest() => _linked = defaultLinked;
}
