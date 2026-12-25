import 'package:shared_preferences/shared_preferences.dart';

/// The 3D sketcher's switches, remembered on this device.
abstract final class Sketch3DPreferences {
  static const String snapKey = 'sketch_3d_snap';
  static const String inferKey = 'sketch_3d_infer';

  /// Slopes as "1 in n" instead of degrees.
  static const String slopeAsRatioKey = 'sketch_3d_slope_as_ratio';

  static Future<({bool snap, bool infer, bool slopeAsRatio})> load() async {
    final prefs = await SharedPreferences.getInstance();
    return (snap: prefs.getBool(snapKey) ?? true, infer: prefs.getBool(inferKey) ?? true, slopeAsRatio: prefs.getBool(slopeAsRatioKey) ?? false);
  }

  static Future<void> save({required bool snap, required bool infer}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(snapKey, snap);
    await prefs.setBool(inferKey, infer);
  }

  static Future<void> saveSlopeAsRatio(bool to) async => (await SharedPreferences.getInstance()).setBool(slopeAsRatioKey, to);
}
