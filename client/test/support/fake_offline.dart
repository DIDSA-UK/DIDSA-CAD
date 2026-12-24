// The app's own slicer without its engine: it looks at what it is given as the real one does, and writes a made-up file.
import 'dart:async';
import 'dart:io';

import 'package:didsa_cad_client/slicer/offline/offline_profiles.dart';
import 'package:didsa_cad_client/slicer/offline/offline_settings.dart';
import 'package:didsa_cad_client/slicer/offline/offline_slicer.dart';
import 'package:didsa_cad_client/slicer/slice_runner.dart' show SliceStopped;
import 'package:didsa_cad_client/slicer/slicer_api.dart';

import 'made_up_gcode.dart';

typedef OfflineAsk = ({String printer, String filament, String quality, Map<String, Object> settings, int parts});

class FakeOfflineSlicer implements OfflineSlicer {
  final List<OfflineAsk> asked = [];
  final List<EngineRun> runs = [];

  /// Runs held back until it is completed.
  Completer<void>? hold;
  String? fails;
  int atOnce = 0, mostAtOnce = 0;

  /// Said after the first note, which is always there.
  List<String> more = const [];

  @override
  Future<OfflineSlice> slice(
    EngineRun run, {
    required PrinterDetails printer,
    required Filament filament,
    required String quality,
    required Map<String, Object> settings,
    required List<OfflinePart> parts,
    required Directory folder,
  }) async {
    asked.add((printer: printer.id, filament: filament.id, quality: quality, settings: settings, parts: parts.length));
    runs.add(run);
    mostAtOnce = ++atOnce > mostAtOnce ? atOnce : mostAtOnce;
    try {
      final chosen = OfflineSettings.check(settings, offlineDefaults(printer, filament, quality), printer);
      while (hold != null && !hold!.isCompleted && !run.stopped) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await Future<void>.delayed(Duration.zero);
      if (run.stopped) throw const SliceStopped();
      if (fails case final code?) throw SlicerApiException(code);
      final file = File('${folder.path}/made-${asked.length}.gcode')..writeAsStringSync(madeUpBracket(layers: 10, support: false).replaceAll(';TYPE:Inner wall', ';TYPE:Outer wall'));
      return OfflineSlice(
        result: SliceResult(
          seconds: 360000 / chosen.number(SettingName.speed),
          grams: 12,
          filamentMm: 4000,
          layers: 10,
          gcodeBytes: file.lengthSync(),
          supportsNeeded: false,
          fullyChecked: true,
        ),
        file: file,
        notes: ['$kNotYetPrinted.', ...more],
      );
    } finally {
      atOnce--;
    }
  }
}
