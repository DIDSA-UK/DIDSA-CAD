/// The printer, filaments and qualities the app knows without a server. All of them are ours.
///
/// Where the numbers come from: Creality's published figures for the Ender-3 V2 Neo (220 x 220 x 250 mm, a 0.4 mm nozzle up to 260 °C, a
/// plate up to 100 °C, up to 120 mm/s, 1.75 mm filament through a Bowden tube), what filament makers print on the spool, and our own first
/// print (docs/slicer-worker-briefs.md): sizes true to 0.1 mm without correction, no rim needed, a gap of one layer lets go of supports, and
/// 210 °C strung less than 220. Nothing is taken from another slicer's profiles: their licences do not allow that here.
///
/// **Not yet tested on a printer.**
library;

import 'dart:math' as math;

import '../my_profiles.dart';
import '../slicer_api.dart';
import 'offline_settings.dart';

const SlicerInfo kOfflineSlicer = SlicerInfo(available: true, engine: 'Kiri:Moto', version: '4.7.0', licence: 'MIT', sourceUrl: 'https://github.com/GridSpace/grid-apps');

/// To be shown beside every result, until the owner has printed with it.
const String kNotYetPrinted = 'Offline profile, not yet tested on a printer';

/// What every id here begins with. None of the server's does.
const String kOfflineIds = 'offline-';

const String kOfflineEnder = '${kOfflineIds}ender-3-v2-neo';
const double _nozzleMm = 0.4;

const List<PrinterSummary> kOfflinePrinters = [
  PrinterSummary(id: kOfflineEnder, maker: 'Creality', name: 'Ender-3 V2 Neo', nozzleMm: _nozzleMm, checked: true),
];

const List<PrintQuality> _qualities = [
  PrintQuality(id: 'offline-fine', name: 'Fine', layerHeightMm: 0.12),
  PrintQuality(id: 'offline-standard', name: 'Standard', layerHeightMm: 0.2),
  PrintQuality(id: 'offline-draft', name: 'Draft', layerHeightMm: 0.28),
];

/// What a filament needs, and the engine is told.
class _Plastic {
  const _Plastic({
    required this.filament,
    required this.nozzleC,
    required this.bedC,
    required this.densityGCm3,
    required this.maxFlowMm3S,
    required this.fanPercent,
    required this.fanOffLayers,
    required this.layerTimeS,
    required this.retractionMm,
    required this.retractionSpeed,
  });

  final Filament filament;
  final double nozzleC, bedC, densityGCm3, maxFlowMm3S, fanPercent, layerTimeS, retractionMm, retractionSpeed;
  final int fanOffLayers;
}

const List<_Plastic> _plastics = [
  _Plastic(
    filament: Filament(id: 'offline-pla', name: 'PLA', type: 'PLA', nozzleLowC: 190, nozzleHighC: 230),
    nozzleC: 210,
    bedC: 60,
    densityGCm3: 1.24,
    maxFlowMm3S: 9,
    fanPercent: 100,
    fanOffLayers: 1,
    layerTimeS: 8,
    retractionMm: 5,
    retractionSpeed: 40,
  ),
  _Plastic(
    filament: Filament(id: 'offline-petg', name: 'PETG', type: 'PETG', nozzleLowC: 220, nozzleHighC: 250),
    nozzleC: 235,
    bedC: 75,
    densityGCm3: 1.27,
    maxFlowMm3S: 7,
    // Much air makes its layers hold on to each other less.
    fanPercent: 40,
    fanOffLayers: 3,
    layerTimeS: 10,
    retractionMm: 5,
    retractionSpeed: 30,
  ),
];

final List<Filament> kOfflineFilaments = [for (final plastic in _plastics) plastic.filament];

/// The printer as the screen knows printers. Null for one that is not ours.
PrinterDetails? offlinePrinter(String id) => id == kOfflineEnder ? _ender : null;

final PrinterDetails _ender = PrinterDetails(
  id: kOfflineEnder,
  maker: 'Creality',
  name: 'Ender-3 V2 Neo',
  nozzleMm: _nozzleMm,
  outline: _rectangle(220, 220),
  excluded: const [],
  heightMm: 250,
  maxNozzleC: 260,
  maxBedC: 100,
  limitsConfirmed: true,
  qualities: _qualities,
  defaultQuality: 'offline-standard',
  maxSpeedMmS: 120,
  maxAccelerationMmS2: 1000,
);

List<PlatePoint> _rectangle(double width, double depth) => [(x: 0, y: 0), (x: width, y: 0), (x: width, y: depth), (x: 0, y: depth)];

/// Why a printer of the user's own cannot be used without a server, in words for the user, or null.
String? whyNotOffline(MyPrinter own) {
  if (offlinePrinter(own.base) == null) return 'This printer is based on one that only the server knows. Connect to it, or choose a printer of the offline slicer.';
  if (own.round || own.zeroInCentre) return 'Without a server, only printers with a square plate and the zero point in a corner can be used.';
  if (!own.confirmed) return "Confirm this printer's size and temperatures first.";
  return null;
}

/// A printer of the user's own, based on one of ours, with qualities for its nozzle. Throws a [SlicerApiException] where [whyNotOffline] says why.
PrinterDetails offlineOwnPrinter(MyPrinter own) {
  final why = whyNotOffline(own);
  if (why != null) throw SlicerApiException('unknown_printer', message: why, field: 'printer');
  final base = offlinePrinter(own.base)!, n = own.numbers, wider = own.nozzleMm / base.nozzleMm;
  return PrinterDetails(
    id: own.id,
    maker: '',
    name: own.name,
    nozzleMm: own.nozzleMm,
    outline: _rectangle(n['width_mm']!, n['depth_mm']!),
    excluded: const [],
    heightMm: n['height_mm']!,
    maxNozzleC: math.min(n['max_nozzle_c']!, kHardestNozzleC),
    maxBedC: math.min(n['max_bed_c']!, kHardestBedC),
    limitsConfirmed: true,
    qualities: [for (final q in base.qualities) PrintQuality(id: q.id, name: q.name, layerHeightMm: _round(q.layerHeightMm * wider, 100))],
    defaultQuality: base.defaultQuality,
    maxSpeedMmS: n['max_speed_mm_s'],
    maxAccelerationMmS2: n['max_acceleration_mm_s2'],
    own: own,
  );
}

double _round(double value, int parts) => (value * parts).roundToDouble() / parts;

/// The filaments [printer] gets hot enough for.
List<Filament> offlineFilaments(PrinterDetails printer) => [
      for (final p in _plastics)
        if (p.nozzleC <= printer.maxNozzleC && p.bedC <= printer.maxBedC) p.filament,
    ];

/// What [printer], [filament] and [quality] come to before the user changes anything, as the server would say it. `more` has only what the
/// offline engine can do; [kNotOffline] says the rest.
SlicerDefaults offlineDefaults(PrinterDetails printer, Filament filament, String quality) {
  _known(printer);
  final plastic = _plasticOf(filament), own = filament.own?.numbers ?? const <String, double>{};
  final layer = printer.qualities.where((q) => q.id == quality).firstOrNull?.layerHeightMm;
  if (layer == null) throw SlicerApiException('unknown_quality', field: 'quality');
  final nozzle = printer.nozzleMm, fastest = printer.maxSpeedMmS!, harder = printer.maxAccelerationMmS2!;
  // Less plastic a second goes through a smaller nozzle than ours, as on the server (`filament_for_nozzle`).
  final flow = own['max_flow_mm3_s'] ?? plastic.maxFlowMm3S * math.pow(math.min(1, printer.nozzleMm / _nozzleMm), 2);
  // The first print's machine is steady at this; a wide nozzle asks for more plastic than it can melt, so it goes slower.
  final speed = math.max(1.0, _round(math.min(math.min(60, fastest), flow / (nozzle * layer)), 1));
  double speedOf(double usual) => math.min(usual, fastest);
  final (:low, :high) = layerRange(nozzle);
  return SlicerDefaults(
    settings: {
      SettingName.layerHeight: layer,
      SettingName.speed: speed,
      SettingName.walls: 3,
      SettingName.infill: 15,
      SettingName.nozzle: own['nozzle_c'] ?? plastic.nozzleC,
      SettingName.bed: own['bed_c'] ?? plastic.bedC,
      SettingName.supports: 'off',
      SettingName.bedGrip: 'auto',
    },
    wallLineMm: nozzle,
    filamentGCm3: own['density_g_cm3'] ?? plastic.densityGCm3,
    maxFlowMm3S: flow,
    maxSpeedMmS: fastest,
    more: {
      'first_layer_height_mm': OfferedSetting.number(_round(nozzle / 2, 100), low: low, high: high),
      'seam': const OfferedSetting.word('nearest', ['nearest', 'back', 'random']),
      'wall_order': const OfferedSetting.word('inner_first', ['inner_first', 'outer_first']),
      'top_layers': OfferedSetting.number(layersFor(layer), low: 0, high: 50, atLeast: 3, leastMm: kSolidMm),
      'bottom_layers': OfferedSetting.number(layersFor(layer), low: 0, high: 50, atLeast: 3, leastMm: kSolidMm),
      'infill_pattern': const OfferedSetting.word('grid', ['grid', 'cubic', 'honeycomb', 'triangles', 'lines']),
      'infill_overlap_percent': const OfferedSetting.number(30, low: 0, high: 60),
      'hole_size_mm': const OfferedSetting.number(0, low: -1, high: 1),
      'outer_size_mm': const OfferedSetting.number(0, low: -1, high: 1),
      'outer_wall_speed_mm_s': OfferedSetting.number(math.max(1.0, _round(speed / 2, 1)), low: 1, high: fastest),
      'first_layer_speed_mm_s': OfferedSetting.number(speedOf(20), low: 1, high: fastest),
      'travel_speed_mm_s': OfferedSetting.number(speedOf(120), low: 1, high: fastest),
      'acceleration_mm_s2': OfferedSetting.number(math.min(500, harder), low: 50, high: harder),
      'first_layer_acceleration_mm_s2': OfferedSetting.number(math.min(300, harder), low: 50, high: harder),
      'fan_percent': OfferedSetting.number(own['fan_percent'] ?? plastic.fanPercent, low: 0, high: 100),
      'fan_off_layers': OfferedSetting.number(own['fan_off_layers']?.round() ?? plastic.fanOffLayers, low: 0, high: 100),
      'layer_time_s': OfferedSetting.number(own['layer_time_s'] ?? plastic.layerTimeS, low: 0, high: 300),
      'support_angle_deg': const OfferedSetting.number(40, low: 1, high: 89),
      'support_side_gap_mm': const OfferedSetting.number(0.4, low: 0, high: 5),
      'brim_width_mm': const OfferedSetting.number(5, low: 0.4, high: 30),
      'brim_gap_mm': const OfferedSetting.number(0, low: 0, high: 2),
      'flow_percent': OfferedSetting.number(own['flow_percent'] ?? 100, low: 70, high: 130),
      'retraction_mm': OfferedSetting.number(own['retraction_mm'] ?? plastic.retractionMm, low: 0, high: 15),
      'retraction_speed_mm_s': OfferedSetting.number(own['retraction_speed_mm_s'] ?? plastic.retractionSpeed, low: 1, high: 200),
      'lift_mm': OfferedSetting.number(own['lift_mm'] ?? 0, low: 0, high: 5),
    },
  );
}

void _known(PrinterDetails printer) {
  if (offlinePrinter(printer.own?.base ?? printer.id) == null) {
    throw SlicerApiException('unknown_printer', message: 'Only the server knows this printer. Connect to it, or choose a printer of the offline slicer.', field: 'printer');
  }
}

_Plastic _plasticOf(Filament filament) {
  final base = filament.own?.base ?? filament.id;
  return _plastics.where((p) => p.filament.id == base).firstOrNull ??
      (throw SlicerApiException('unknown_filament', message: 'Only the server knows this filament. Connect to it, or choose PLA or PETG.', field: 'filament'));
}

/// The settings the user gave this filament of theirs that the offline engine cannot follow, by the server's names.
List<String> notFollowed(Filament filament) => [
      for (final name in filament.own?.numbers.keys ?? const <String>[])
        if (name == 'fan_low_percent' || name == 'bridge_fan_percent') name,
    ];

/// The first layer's temperatures when the rest is printed at [nozzle] and [bed]. Where [filament] has its own, they keep their difference, so
/// that the user's temperature for a print moves both. The rules are the server's (`build` in `settings.py`): a cold plate stays cold, and
/// from a filament that is usually printed on a cold plate there is no difference to keep.
({double nozzle, double bed}) firstLayerHeat(Filament filament, {required double nozzle, required double bed}) {
  final own = filament.own?.numbers ?? const <String, double>{}, plastic = _plasticOf(filament);
  final usualNozzle = own['nozzle_c'] ?? plastic.nozzleC, usualBed = own['bed_c'] ?? plastic.bedC;
  final firstBed = own['first_layer_bed_c'] ?? usualBed;
  return (
    nozzle: nozzle + (own['first_layer_nozzle_c'] ?? usualNozzle) - usualNozzle,
    bed: bed == usualBed
        ? firstBed
        : bed == 0 || (usualBed != 0 && firstBed == 0)
            ? 0
            : bed + (usualBed == 0 ? 0 : firstBed - usualBed),
  );
}
