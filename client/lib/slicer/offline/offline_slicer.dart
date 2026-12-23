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

import '../slice_runner.dart' show SliceStopped;
import '../slicer_api.dart';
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
    final heat = firstLayerHeat(filament);
    final angle = chosen.number('support_angle_deg');
    final model = await _lookOver(parts, printer, angle);
    check();
    final rim = _rim(chosen, model, printer);
    final made = await _engine.run(
      run,
      vertices: model.vertices,
      settings: engineSettings(chosen, printer, maxFlowMm3S: defaults.maxFlowMm3S!, min: model.min, max: model.max, rim: rim),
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
    final (:sums, :layers, :bytes) = await _finish(made.lines, chosen, printer, heat, model.min, model.max, limits, file.path);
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
        for (final name in notFollowed(filament)) 'Your filament has a setting the offline slicer cannot follow. ${kNotOffline[name]}',
      ],
    );
  }
}

// These two in functions of their own, so that nothing else goes along to the other isolate.

Future<OfflineModel> _lookOver(List<OfflinePart> parts, PrinterDetails printer, double angle) => Isolate.run(() => readParts(parts, printer, supportBelowDeg: angle));

Future<({FileSums sums, int layers, int bytes})> _finish(List<String> engine, OfflineSettings chosen, PrinterDetails printer, FirstLayerHeat heat, Place min, Place max, SafetyLimits limits, String path) =>
    Isolate.run(() {
      final written = writePrinterFile(engine, chosen, printer, firstLayer: heat);
      _allThere(written, chosen, min, max);
      final text = '${written.lines.join('\n')}\n';
      final file = File(path);
      try {
        file.writeAsStringSync(text, flush: true);
        // What is on the disk is what will be saved, so that is what is checked.
        final sums = checkGcode(file.readAsLinesSync(), limits);
        return (sums: sums, layers: written.layers, bytes: file.lengthSync());
      } on UnsafeGcode catch (e) {
        file.deleteSync();
        throw SlicerApiException('unsafe_gcode', message: 'The finished file failed our safety check, so it is not offered: it ${e.why}${e.line == 0 ? '' : ' (line ${e.line})'}.');
      } on FileSystemException {
        throw SlicerApiException('slicer_failed', message: 'The file could not be kept on this device. Is it full?');
      }
    });

/// The engine lets some of its own errors go by. A print that is not as large as the part has lost something on the way.
void _allThere(PrinterFile made, OfflineSettings s, Place min, Place max) {
  final layer = s.number(SettingName.layerHeight);
  final off = 1.0 + s.number('outer_size_mm').abs();
  if (made.top < max.z - 1.5 * layer ||
      made.top > max.z + 1.5 * layer ||
      made.low.x > min.x + off ||
      made.low.y > min.y + off ||
      made.high.x < max.x - off ||
      made.high.y < max.y - off) {
    throw SlicerApiException('slicer_failed', message: 'The offline slicer left out some of this part, so the file was not kept. The part may be too thin there, or the model faulty.');
  }
}

/// Whether to print a rim round the part. "Auto" is for one that stands on little for its height, as long as there is room.
bool _rim(OfflineSettings s, OfflineModel model, PrinterDetails printer) {
  final grip = s.word(SettingName.bedGrip);
  if (grip == 'off') return false;
  if (grip == 'auto' && model.max.z < 4 * math.sqrt(model.standsOnMm2)) return false;
  final wide = s.number('brim_width_mm') + s.number('brim_gap_mm') + printer.nozzleMm;
  final room = model.min.x >= wide && model.min.y >= wide && model.max.x <= printer.outline[2].x - wide && model.max.y <= printer.outline[2].y - wide;
  if (room) return true;
  if (grip == 'auto') return false;
  throw SlicerApiException('off_plate', message: 'There is no room on the plate for the rim round the part. Move the part, or turn bed grip off.', field: SettingName.bedGrip);
}
