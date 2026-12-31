import 'package:shared_preferences/shared_preferences.dart';

import 'feature_picker_sheet.dart';

/// The features chosen last, the newest first, kept in the app's preferences: the row above the groups of the Start menu and the picker.
abstract final class RecentFeatures {
  static const String key = 'recent_features';
  static const int most = 4;

  static Future<List<FeaturePickerAction>> load() async => _read(await SharedPreferences.getInstance());

  /// Puts [action] first, and answers with the new list.
  static Future<List<FeaturePickerAction>> used(FeaturePickerAction action) async {
    final prefs = await SharedPreferences.getInstance();
    final recent = [action, ..._read(prefs).where((a) => a != action)].take(most).toList();
    await prefs.setStringList(key, [for (final a in recent) a.name]);
    return recent;
  }

  /// A name another version wrote is left out.
  static List<FeaturePickerAction> _read(SharedPreferences prefs) {
    final byName = FeaturePickerAction.values.asNameMap();
    return [for (final name in prefs.getStringList(key) ?? const <String>[]) byName[name]].nonNulls.toList();
  }
}
