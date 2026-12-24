/// The settings of one offline slice: checked, under our own names, and put in the engine's words.
library;

import 'dart:math' as math;

import '../setting_table.dart' show aboutSetting;
import '../slicer_api.dart';
import '../slicer_format.dart' show formatNumber;

/// How thick a solid top or bottom is at least.
const double kSolidMm = 0.8;

int layersFor(double layerMm) => math.max(3, (kSolidMm / layerMm - 0.01).ceil());

/// A thinner layer than this the nozzle smears, a thicker one does not hold on to the last.
({double low, double high}) layerRange(double nozzleMm) => (low: (nozzleMm * 20).roundToDouble() / 100, high: (nozzleMm * 75).roundToDouble() / 100);

/// What the server's slicer has a setting for and the offline one cannot do, and what it does instead. The rest of the setting table works,
/// each measured in the finished file (`test/live/offline_engine_live_test.dart`).
const Map<String, String> kNotOffline = {
  'top_smoothing': 'The top is not gone over again.',
  'outer_wall_line_mm': 'All lines are as wide as the nozzle.',
  'inner_wall_line_mm': 'All lines are as wide as the nozzle.',
  'top_line_mm': 'All lines are as wide as the nozzle.',
  'first_layer_line_mm': 'All lines are as wide as the nozzle.',
  'infill_line_mm': 'All lines are as wide as the nozzle.',
  'closed_gap_mm': 'Every gap stays as wide as it is in the design.',
  'first_layer_shrink_mm': 'The first layer is as large as the part.',
  'inner_wall_speed_mm_s': 'Inside walls are printed at the speed of the inside.',
  'solid_infill_speed_mm_s': 'Solid layers are printed at the speed of the inside.',
  'top_speed_mm_s': 'The top is printed at the speed of the inside.',
  'support_speed_mm_s': 'Supports are printed at the speed of the inside.',
  'bridge_speed_mm_s': 'Bridges have no speed of their own.',
  'outer_wall_acceleration_mm_s2': 'The outside walls speed up like the rest.',
  'fan_low_percent': 'The fan blows the same on every layer.',
  'bridge_fan_percent': 'The fan blows the same on every layer.',
  'support_shape': 'Supports are always blocks.',
  'support_from_plate_only': 'Supports can also stand on the part.',
  'support_gap_mm': 'The gap above supports is one layer.',
  'support_gap_below_mm': 'The gap below supports is one layer.',
  'skirt_loops': 'One line is printed at the front of the plate first.',
  'skirt_distance_mm': 'One line is printed at the front of the plate first.',
};

/// Checked settings, each with a value: the user's, or the profile's.
class OfflineSettings {
  /// Throws a [SlicerApiException] that names the setting, for one the engine does not have, or a value out of its range.
  factory OfflineSettings.check(Map<String, Object> chosen, SlicerDefaults defaults, PrinterDetails printer) {
    Never no(String name, String code, [String? words]) => throw SlicerApiException(code, message: words, field: name);
    final layers = layerRange(printer.nozzleMm);
    final usual = <String, OfferedSetting>{
      SettingName.layerHeight: OfferedSetting.number(defaults.settings[SettingName.layerHeight]! as num, low: layers.low, high: layers.high),
      SettingName.speed: OfferedSetting.number(defaults.settings[SettingName.speed]! as num, low: 1, high: defaults.maxSpeedMmS!),
      SettingName.walls: OfferedSetting.number(defaults.settings[SettingName.walls]! as num, low: 1, high: 10),
      SettingName.infill: OfferedSetting.number(defaults.settings[SettingName.infill]! as num, low: 0, high: 100),
      SettingName.nozzle: OfferedSetting.number(defaults.settings[SettingName.nozzle]! as num, low: 150, high: printer.maxNozzleC),
      SettingName.bed: OfferedSetting.number(defaults.settings[SettingName.bed]! as num, low: 0, high: printer.maxBedC),
      SettingName.supports: OfferedSetting.word(defaults.settings[SettingName.supports]! as String, const ['off', 'on']),
      SettingName.bedGrip: OfferedSetting.word(defaults.settings[SettingName.bedGrip]! as String, const ['off', 'auto', 'on']),
    };
    final offered = {...usual, ...defaults.more};
    for (final name in chosen.keys) {
      if (offered.containsKey(name)) continue;
      final label = aboutSetting(name)?.label ?? name;
      no(name, 'unknown_setting', kNotOffline.containsKey(name) ? 'The offline slicer cannot set "$label". ${kNotOffline[name]}' : 'The offline slicer does not know the setting "$label".');
    }
    void check(String name, Object value) {
      final setting = offered[name]!;
      if (setting.takes(value) && (value is! num || value.isFinite) && (!_whole.contains(name) || value == (value as num).roundToDouble())) return;
      if ((name == SettingName.nozzle || name == SettingName.bed) && value is num && value > setting.high!) no(name, 'over_temperature');
      no(name, 'out_of_range', setting.choices != null ? null : '"${aboutSetting(name)?.label ?? name}" goes from ${formatNumber(setting.low!)} to ${formatNumber(setting.high!)}.');
    }

    chosen.forEach(check);
    final layer = (chosen[SettingName.layerHeight] ?? defaults.settings[SettingName.layerHeight]!) as num;
    final speed = (chosen[SettingName.speed] ?? defaults.settings[SettingName.speed]!) as num;
    final all = <String, Object>{
      for (final MapEntry(key: name, value: setting) in offered.entries)
        name: chosen[name] ??
            // Those that follow another one do so unless the user set them.
            switch (name) {
              'top_layers' || 'bottom_layers' => layersFor(layer.toDouble()),
              'outer_wall_speed_mm_s' => math.max(1, (setting.value as num) * speed / (defaults.settings[SettingName.speed]! as num)),
              _ => setting.value,
            },
    };
    // Those of a filament of the user's own came in as the usual ones.
    all.forEach(check);
    return OfflineSettings._(all);
  }

  const OfflineSettings._(this._values);

  static const Set<String> _whole = {SettingName.walls, 'top_layers', 'bottom_layers', 'fan_off_layers'};

  final Map<String, Object> _values;

  double number(String name) => (_values[name]! as num).toDouble();
  String word(String name) => _values[name]! as String;
}

/// The volume the engine pushes out for a line is that of a thread as wide as the line and as high as the layer with round sides cut off to
/// an ellipse, pi/4 of a full one. Lines are laid one line width apart, so a solid layer needs a full one.
const double _fullLine = 4 / math.pi;

/// It counts this twice for solid layers.
final double _solidLine = math.sqrt(_fullLine);

/// Its other pattern, gyroid, is left out: it hardly follows the number it is given, and when it is dense it does not finish.
const Map<String, String> _patterns = {'grid': 'grid', 'cubic': 'cubic', 'honeycomb': 'hex', 'triangles': 'triangle', 'lines': 'linear'};

/// How much of the inside [pattern] fills when the engine is told [told], both from 0 to 1: each draws its own way. [apart] is what it keeps
/// between lines side by side.
double _filled(String pattern, double told, double line, double apart) {
  final cell = line / told;
  return switch (pattern) {
    'grid' => line * math.sqrt2 / (cell + apart / 2),
    'honeycomb' => line * 4 / 3 / (apart + math.sqrt(3) / 4 * cell),
    'triangles' => line * (math.sqrt(math.pow(1.25 * cell + apart, 2) + math.pow(1.25 * cell, 2)) / (1.25 * cell) + 1) / (1.25 * cell + 2 * apart + line / 2),
    // Every third layer goes slantwise.
    'cubic' => told * (2 + math.sqrt2) / 3,
    _ => told,
  };
}

/// What the engine must be told so that [wanted] of the inside is filled.
double _toTell(String pattern, double wanted, double line, double apart) {
  if (wanted <= 0 || wanted >= 1) return wanted.clamp(0, 1).toDouble();
  var low = 0.0, high = 1.0;
  for (var i = 0; i < 40; i++) {
    final middle = (low + high) / 2;
    if (_filled(pattern, middle, line, apart) < wanted) {
      low = middle;
    } else {
      high = middle;
    }
  }
  return high;
}

/// A place on the plate, in mm from its corner.
typedef Place = ({double x, double y, double z});

/// [min] and [max] are the edges of everything on the plate. [liftMm] when it is not the setting's.
Map<String, Object?> engineSettings(OfflineSettings s, PrinterDetails printer, {required double maxFlowMm3S, required Place min, required Place max, required bool rim, double? liftMm}) {
  final width = printer.outline[2].x, depth = printer.outline[2].y, line = printer.nozzleMm;
  final flow = s.number('flow_percent') / 100, speed = s.number(SettingName.speed), first = s.number('first_layer_speed_mm_s'), outside = s.number('outer_wall_speed_mm_s');
  final seam = s.word('seam');
  return {
    'mode': 'FDM',
    'render': false,
    'controller': {'threaded': true},
    'filter': {'FDM': 'internal'},
    'bounds': {
      'min': {'x': min.x - width / 2, 'y': min.y - depth / 2, 'z': 0},
      'max': {'x': max.x - width / 2, 'y': max.y - depth / 2, 'z': max.z},
    },
    'device': {
      'bedWidth': width,
      'bedDepth': depth,
      'maxHeight': printer.heightMm,
      'bedRound': false,
      'bedBelt': false,
      'originCenter': false,
      'extrudeAbs': false,
      'deviceZMax': 0,
      'gcodeTime': 1,
      // The start, the end, the heat and the fan are not the engine's business: `printer_code.dart` writes them.
      'gcodePre': [';; PREAMBLE OFF', 'M83'],
      for (final part in ['Post', 'Fan', 'Layer', 'Track', 'Feature', 'Change']) 'gcode$part': <String>[],
      'extruders': [
        {'extFilament': kFilamentMm, 'extNozzle': printer.nozzleMm, 'extOffsetX': 0, 'extOffsetY': 0},
      ],
      'fwRetract': false,
      'extras': <String, Object?>{},
    },
    'process': {
      'processName': 'didsa',
      'ranges': <Object?>[],
      'sliceHeight': s.number(SettingName.layerHeight),
      'firstSliceHeight': s.number('first_layer_height_mm'),
      'sliceMinHeight': 0,
      'sliceAdaptive': false,
      'sliceZInterleave': false,
      'sliceLineWidth': line,
      'sliceShells': s.number(SettingName.walls).round(),
      'sliceShellOrder': s.word('wall_order') == 'outer_first' ? 'out-in' : 'in-out',
      'outputAlternating': false,
      'sliceDetectThin': 'basic',
      'sliceTopLayers': s.number('top_layers').round(),
      'sliceBottomLayers': s.number('bottom_layers').round(),
      'sliceSolidMinArea': 1,
      'sliceSolidMinThick': line,
      'sliceCompInner': s.number('hole_size_mm'),
      // It takes off what it is given.
      'sliceCompOuter': -s.number('outer_size_mm'),
      'sliceFillType': _patterns[s.word('infill_pattern')],
      'sliceFillSparse': _toTell(s.word('infill_pattern'), s.number(SettingName.infill) / 100, line, line * (1 - s.number('infill_overlap_percent') / 100)),
      'sliceFillOverlap': s.number('infill_overlap_percent') / 100,
      'sliceFillAngle': 45,
      'sliceFillGrow': 0,
      'sliceFillRepeat': 1,
      'sliceFillWidth': 1,
      // From where the last layer ended, from behind the plate, or anywhere.
      'sliceLayerStart': const {'nearest': 'last', 'back': 'position', 'random': 'random'}[seam],
      'sliceLayerStartX': width / 2,
      'sliceLayerStartY': depth * 2,
      'sliceSupportType': s.word(SettingName.supports) == 'on' ? 'automatic' : 'disabled',
      // Ours is how flat a slope is, the engine's how far it leans.
      'sliceSupportAngle': 90 - s.number('support_angle_deg'),
      'sliceSupportDensity': 0.15,
      'sliceSupportOffset': s.number('support_side_gap_mm'),
      'sliceSupportExtra': 0,
      'sliceSupportGap': true,
      'sliceSupportOutline': true,
      'sliceSupportNozzle': 0,
      'sliceSupportTree': false,
      'outputFeedrate': speed,
      'outputFinishrate': outside,
      'outputSeekrate': s.number('travel_speed_mm_s'),
      'firstLayerRate': first,
      'firstLayerFillRate': first,
      'outputMinSpeed': [10.0, speed, outside, first].reduce(math.min),
      'outputMinLayerTime': s.number('layer_time_s'),
      'outputMaxFlowrate': maxFlowMm3S,
      'outputShellMult': _fullLine * flow,
      'outputSparseMult': _fullLine * flow,
      'outputFillMult': _solidLine * math.sqrt(flow),
      'outputRetractDist': s.number('retraction_mm'),
      'outputRetractSpeed': s.number('retraction_speed_mm_s'),
      'outputRetractDwell': 0,
      'outputRetractWipe': 0,
      'outputCoastDist': 0,
      'outputScarfLength': 0,
      'outputShortPoly': 0,
      'outputLayerRetract': false,
      'outputAvoidGaps': true,
      'zHopDistance': liftMm ?? s.number('lift_mm'),
      'outputBrimCount': rim ? math.max(1, (s.number('brim_width_mm') / line).round()) : 0,
      'outputBrimOffset': rim ? s.number('brim_gap_mm') : 0,
      'outputRaft': false,
      'outputDraftShield': false,
      'outputPurgeTower': 0,
      'outputLoops': 0,
      'outputInvertX': false,
      'outputInvertY': false,
      'antiBacklash': 0,
      'fdmArcEnabled': false,
      'firstLayerYOffset': 0,
      'firstLayerBrim': 0,
      'firstLayerBrimGap': 0,
      // Nobody reads these as long as they are the same: no line of the engine's sets a temperature, and one that did would be refused.
      'outputTemp': s.number(SettingName.nozzle),
      'firstLayerNozzleTemp': s.number(SettingName.nozzle),
      'outputBedTemp': s.number(SettingName.bed),
      'firstLayerBedTemp': s.number(SettingName.bed),
      'outputFanSpeed': 0,
      'firstLayerFanSpeed': 0,
      'outputFanLayer': 0,
    },
  };
}

/// All our printers take this.
const double kFilamentMm = 1.75;
