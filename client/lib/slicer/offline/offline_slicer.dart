/// Slicing in the app, without a server: parts and settings in, a file for the printer out that has passed the app's own check.
///
/// The parts are checked before the engine gets them, the engine runs in a sealed web view (`offline_engine.dart`), its moves are written
/// into a file of our own (`printer_code.dart`), and that file is read from the start (`gcode_safety.dart`). Only then is there a file.
///
/// **Not yet tested on a printer.** Whoever shows a result shows [kNotYetPrinted] beside it.
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import '../slice_runner.dart' show SliceStopped;
import '../slicer_api.dart';
import '../slicer_format.dart' show formatNumber;
import 'gcode_safety.dart';
import 'offline_engine.dart';
import 'offline_model.dart';
import 'offline_profiles.dart';
import 'offline_settings.dart';
import 'printer_code.dart';

export 'offline_engine.dart' show EngineRun, kNoEngine;
export 'offline_model.dart' show OfflinePart;

class OfflineSlice {
  const OfflineSlice({required this.result, required this.file, required this.notes});

  final SliceResult result;

  /// The checked file. Whoever asked for it deletes it.
  final File file;

  /// What the user should know about it, in whole sentences.
  final List<String> notes;
}

class OfflineSlicer {
  OfflineSlicer({OfflineEngine? engine}) : _engine = engine ?? OfflineEngine();

  final OfflineEngine _engine;

  /// The file is made in [folder]. [printer] is one of [kOfflinePrinters], as [offlinePrinter] gives it, or [offlineOwnPrinter]. The parts must
  /// not be in each other's way: that is for whoever puts them on the plate.
  ///
  /// Throws a [SlicerApiException] as the server would, and [SliceStopped] when [run] was stopped.
  Future<OfflineSlice> slice(
    EngineRun run, {
    required PrinterDetails printer,
    required Filament filament,
    required String quality,
    required Map<String, Object> settings,
    required List<OfflinePart> parts,
    required Directory folder,
  }) async {
    void check() {
      if (run.stopped) throw const SliceStopped();
    }

    final defaults = offlineDefaults(printer, filament, quality);
    final chosen = OfflineSettings.check(settings, defaults, printer);
    final heat = firstLayerHeat(filament, nozzle: chosen.number(SettingName.nozzle), bed: chosen.number(SettingName.bed));
    final angle = chosen.number('support_angle_deg');
    final grows = math.max(0.0, chosen.number('outer_size_mm')) / 2;
    final model = await _lookOver(parts, printer, angle, grows);
    check();
    final rim = _rim(chosen, model, printer, grows);
    final (:lift, note: aboutLift) = _lift(chosen, model, printer);
    final made = await _engine.run(
      run,
      vertices: model.vertices,
      settings: engineSettings(chosen, printer, maxFlowMm3S: defaults.maxFlowMm3S!, min: model.min, max: model.max, rim: rim, liftMm: lift),
    );
    check();

    final file = File('${folder.path}${Platform.pathSeparator}offline-${DateTime.now().microsecondsSinceEpoch}.gcode');
    final limits = SafetyLimits(
      width: printer.outline[2].x,
      depth: printer.outline[2].y,
      height: printer.heightMm,
      nozzleC: printer.maxNozzleC,
      bedC: printer.maxBedC,
      speedMmS: printer.maxSpeedMmS!,
      accelerationMmS2: printer.maxAccelerationMmS2!,
      nozzleMm: printer.nozzleMm,
      retractionMm: chosen.number('retraction_mm'),
      retractionSpeedMmS: math.max(30, chosen.number('retraction_speed_mm_s')),
    );
    final (:sums, :layers, :bytes, :thin) = await _finish(made.lines, chosen, printer, heat, model, limits, file.path);
    if (run.stopped) {
      await file.delete().catchError((_) => file);
      throw const SliceStopped();
    }
    final radius = kFilamentMm / 2;
    return OfflineSlice(
      result: SliceResult(
        seconds: sums.seconds,
        grams: sums.filamentMm * math.pi * radius * radius / 1000 * defaults.filamentGCm3,
        filamentMm: sums.filamentMm,
        layers: layers,
        gcodeBytes: bytes,
        supportsNeeded: model.hangs && chosen.word(SettingName.supports) == 'off',
        fullyChecked: true,
      ),
      file: file,
      notes: [
        '$kNotYetPrinted.',
        if (aboutLift != null) aboutLift,
        if (thin > 0) 'Some tips or edges are thinner than a line of plastic and are left out: up to ${formatNumber(thin, decimals: 1)} mm.',
        for (final name in notFollowed(filament)) 'Your filament has a setting the offline slicer cannot follow. ${kNotOffline[name]}',
      ],
    );
  }
}

// These two in functions of their own, so that nothing else goes along to the other isolate.

Future<OfflineModel> _lookOver(List<OfflinePart> parts, PrinterDetails printer, double angle, double grows) =>
    Isolate.run(() => readParts(parts, printer, supportBelowDeg: angle, grows: grows));

Future<({FileSums sums, int layers, int bytes, double thin})> _finish(
        List<String> engine, OfflineSettings chosen, PrinterDetails printer, FirstLayerHeat heat, OfflineModel model, SafetyLimits limits, String path) =>
    Isolate.run(() {
      final written = writePrinterFile(engine, chosen, printer, firstLayer: heat, ground: Ground(model, printer.outline[2].x, printer.outline[2].y));
      final thin = _allThere(written, chosen, printer, model);
      final text = '${written.lines.join('\n')}\n';
      final file = File(path);
      try {
        file.writeAsStringSync(text, flush: true);
        // What is on the disk is what will be saved, so that is what is checked.
        final sums = checkGcode(file.readAsLinesSync(), limits);
        return (sums: sums, layers: written.layers, bytes: file.lengthSync(), thin: thin);
      } on UnsafeGcode catch (e) {
        file.deleteSync();
        throw SlicerApiException('unsafe_gcode', message: 'The finished file failed our safety check, so it is not offered: it ${e.why}${e.line == 0 ? '' : ' (line ${e.line})'}.');
      } on FileSystemException {
        // Half a file would take the last of the room.
        try {
          file.deleteSync();
        } on FileSystemException {
          // It was never there.
        }
        throw SlicerApiException('slicer_failed', message: 'The file could not be kept on this device. Is it full?');
      }
    });

/// The engine lets some of its own errors go by, and says nothing of what is too thin for it. Every part must be there on every layer, and as
/// large as it is. Only a tip or an edge thinner than a line may be missing: how much of one, in mm, or 0.
double _allThere(PrinterFile made, OfflineSettings s, PrinterDetails printer, OfflineModel model) {
  final line = printer.nozzleMm, layer = s.number(SettingName.layerHeight);
  final usual = 0.8 + s.number('outer_size_mm').abs();
  var thin = 0.0, begin = 0;
  for (final (i, part) in model.parts.indexed) {
    final got = made.parts[i], mesh = Float32List.sublistView(model.vertices, begin, part.end);
    begin = part.end;
    if (got.lastLayer < 0 || got.top == 0) throw SlicerApiException('empty_layer', message: 'A part on the plate is too thin to print: nothing of it would be there.', field: 'items[$i]');
    if (got.broken) throw SlicerApiException('empty_layer', field: 'items[$i]');
    // The lines' middles are half a line inside. The model has the middle of the plate at 0,0.
    final cx = printer.outline[2].x / 2, cy = printer.outline[2].y / 2;
    for (final (missing, most, axis, from, to) in [
      (got.lowX - line / 2 - part.min.x, usual, 0, got.lowX - line / 2 - cx, part.min.x - cx),
      (part.max.x - got.highX - line / 2, usual, 0, got.highX + line / 2 - cx, part.max.x - cx),
      (got.lowY - line / 2 - part.min.y, usual, 1, got.lowY - line / 2 - cy, part.min.y - cy),
      (part.max.y - got.highY - line / 2, usual, 1, got.highY + line / 2 - cy, part.max.y - cy),
      (part.max.z - got.top, 1.5 * layer, 2, got.top, part.max.z),
    ]) {
      if (missing <= most) continue;
      // Cut in the piece that is missing, from as far out as rounding can explain: at its foot is the body it stood on.
      final foot = 0.7 * most / missing;
      if (missing > 10 * line || [for (final share in [foot, (foot + 1) / 2, 0.95]) thicknessAt(mesh, axis, from + (to - from) * share)].any((t) => t > 2 * line)) {
        throw SlicerApiException('slicer_failed', message: 'The offline slicer left out some of this part, so the file was not kept. The part may be too thin there, or the model faulty.', field: 'items[$i]');
      }
      thin = math.max(thin, missing);
    }
    if (got.top > part.max.z + 1.5 * layer) throw SlicerApiException('slicer_failed', field: 'items[$i]');
  }
  return thin;
}

/// How far the nozzle is lifted between places, and what to say when that is not what was asked for.
({double lift, String? note}) _lift(OfflineSettings s, OfflineModel model, PrinterDetails printer) {
  final wanted = s.number('lift_mm');
  if (wanted == 0) return (lift: 0, note: null);
  // The engine lifts and lowers it together with the filament. Without pulling back it would go up and stay there.
  if (s.number('retraction_mm') == 0) return (lift: 0, note: 'The nozzle is not lifted between places, because the filament is not pulled back.');
  // A layer goes on where its middle is still in the part, so the last one can end half a layer above it.
  final room = math.max(0.0, ((printer.heightMm - model.max.z - s.number(SettingName.layerHeight) / 2) * 100).floorToDouble() / 100);
  if (wanted <= room) return (lift: wanted, note: null);
  return (lift: room, note: 'The nozzle is lifted only ${formatNumber(room)} mm between places: the part is nearly as tall as the printer.');
}

/// Whether to print a rim round the part. "Auto" is for one that stands on little for its height, as long as there is room.
bool _rim(OfflineSettings s, OfflineModel model, PrinterDetails printer, double grows) {
  final grip = s.word(SettingName.bedGrip);
  if (grip == 'off') return false;
  if (grip == 'auto' && model.max.z < 4 * math.sqrt(model.standsOnMm2)) return false;
  final wide = s.number('brim_width_mm') + s.number('brim_gap_mm') + printer.nozzleMm + grows;
  final room = model.min.x >= wide && model.min.y >= wide && model.max.x <= printer.outline[2].x - wide && model.max.y <= printer.outline[2].y - wide;
  if (room) return true;
  if (grip == 'auto') return false;
  throw SlicerApiException('off_plate', message: 'There is no room on the plate for the rim round the part. Move the part, or turn bed grip off.', field: SettingName.bedGrip);
}
