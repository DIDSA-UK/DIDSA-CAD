/// What the slicer's screen knows, put into a request for an AI.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'ai_answer.dart';
import 'ai_request.dart';
import 'my_filament_form.dart' show filamentField;
import 'my_printer_form.dart';
import 'my_profiles.dart';
import 'plate_geometry.dart' show PlateBounds;
import 'setting_table.dart';
import 'slicer_api.dart';
import 'slicer_controller.dart';
import 'slicer_format.dart' show formatNumber;
import 'slicer_part.dart';
import 'ways_up_sheet.dart' show PictureOf;

/// More kinds of part than this are not told of, and more than [_mostShown] not shown.
const int _mostKinds = 20, _mostShown = 3;

/// The models go along only when all of them together are no larger: chat apps refuse larger files.
const int kMostModelBytes = 20 * 1024 * 1024;

const List<SettingWord> kPlateShapes = [(value: 'rectangle', label: 'Rectangular plate', help: ''), (value: 'round', label: 'Round plate', help: 'Its width and depth are then the same: the size across.')];
const List<SettingWord> kZeroPoints = [(value: 'corner', label: 'Front left corner', help: ''), (value: 'centre', label: 'Middle of the plate', help: '')];

/// Every setting there is for this printer, as it is now.
List<AskedSetting> _settings(SlicerController slicer) {
  final printer = slicer.printer!;
  return [
    for (final about in slicer.allSettings)
      switch (about.name) {
        SettingName.walls => AskedSetting(
            name: about.name,
            label: 'Walls',
            help: 'How many lines make up the outside of the part. Each is about ${formatNumber(slicer.wallLineMm)} mm wide.',
            value: slicer.setting(about.name),
            usual: slicer.defaultFor(about.name),
            low: 1,
            high: 10,
            whole: true,
          ),
        final name => () {
            final offered = slicer.offeredFor(name);
            final (double? low, double? high) = switch (name) {
              SettingName.nozzle => (150, math.min(printer.maxNozzleC, kHardestNozzleC)),
              SettingName.bed => (0, math.min(printer.maxBedC, kHardestBedC)),
              SettingName.speed => (1, printer.maxSpeedMmS),
              SettingName.infill => (0, 100),
              SettingName.layerHeight => (0.04, printer.nozzleMm * 0.8),
              _ => (offered?.low, offered?.high),
            };
            return AskedSetting(
              name: name,
              label: about.label,
              help: about.helpInFull,
              unit: about.unit,
              value: slicer.setting(name),
              usual: slicer.defaultFor(name),
              low: low,
              high: high,
              whole: about.whole,
              words: switch (name) {
                SettingName.supports => const [(value: 'off', label: 'Off', help: ''), (value: 'on', label: 'On', help: '')],
                SettingName.bedGrip => const [(value: 'off', label: 'Off', help: ''), (value: 'auto', label: 'The slicer decides', help: ''), (value: 'on', label: 'On', help: '')],
                _ => [for (final word in about.words) if (offered?.choices?.contains(word.value) ?? false) word],
              },
              follows: about.follows,
            );
          }(),
      },
  ];
}

Map<String, Object> _aboutPrinter(PrinterDetails printer) {
  final box = PlateBounds.of(printer.outline);
  return {
    'nozzle_mm': printer.nozzleMm,
    'plate_mm': [box.width, box.depth],
    'plate_shape': plateOf(printer).round ? 'round' : 'rectangle',
    'height_mm': printer.heightMm,
    'highest_nozzle_c': printer.maxNozzleC,
    'highest_plate_c': printer.maxBedC,
  };
}

Map<String, Object> _aboutFilament(Filament filament) => {
      'kind': filament.type,
      if (filament.nozzleLowC case final low?) 'meant_for_lowest_c': low,
      if (filament.nozzleHighC case final high?) 'meant_for_highest_c': high,
    };

/// One of each kind of part: copies are the same size, and stand the same way up.
Map<PlatePart, int> _kinds(SlicerController slicer) {
  final first = <int, PlatePart>{}, count = <int, int>{};
  for (final part in slicer.parts) {
    first.putIfAbsent(part.link, () => part);
    count.update(part.link, (n) => n + 1, ifAbsent: () => 1);
  }
  return {for (final MapEntry(key: link, value: part) in first.entries) part: count[link]!};
}

AskedPart _part(PlatePart part, int copies) {
  final box = part.placement.foot.bounds, mesh = part.model.mesh;
  // One thinned out for drawing has holes all over.
  final sums = mesh.triangleCount == mesh.sourceTriangleCount ? measured(mesh.positions, part.rows) : null;
  return AskedPart(size: [box.width, box.depth, part.topMm], copies: copies, volumeCm3: sums?.volume, overhangCm2: sums?.overhang);
}

Future<Uint8List?> _picture(PlatePart part, {required bool fromBehind}) async {
  final at = part.placement, shown = fromBehind ? at.turnedTo(at.turn + 180) : at;
  final pixels = Uint32List.sublistView(await PictureOf(shown).draw(part.model.mesh.positions));
  for (var i = 0; i < pixels.length; i++) {
    if (pixels[i] == 0) pixels[i] = 0xFFFFFFFF;
  }
  final made = Completer<ui.Image>();
  ui.decodeImageFromPixels(Uint8List.sublistView(pixels), PictureOf.width, PictureOf.height, ui.PixelFormat.rgba8888, made.complete);
  final image = await made.future;
  try {
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    return png?.buffer.asUint8List();
  } finally {
    image.dispose();
  }
}

/// For the settings of what is on the plate. [models]: also the parts themselves.
Future<AiRequest> aboutPrint(SlicerController slicer, {required String wish, required bool pictures, required bool models}) async {
  final printer = slicer.printer!, filament = slicer.filament!, kinds = _kinds(slicer), result = slicer.outOfDate ? null : slicer.result;
  final shown = [...kinds.keys.take(_mostShown)], files = {for (final part in shown) part.model.stl};
  var bytes = 0;
  if (models) {
    for (final file in files) {
      bytes += await file.length();
    }
  }
  return AiRequest(
    job: AiJob.tune,
    printer: printer.name,
    filament: filament.name,
    wish: wish,
    facts: {
      'printer': _aboutPrinter(printer),
      'filament': _aboutFilament(filament),
      'print_setting': slicer.quality!.name,
      if (result != null) 'as_it_is_now': {'minutes': (result.seconds / 60).round(), 'grams': result.grams},
      // Not the slice's own word: one with supports does not say.
      if (slicer.supportsNeeded case final needed?) 'needs_supports': needed,
    },
    settings: _settings(slicer),
    parts: [for (final MapEntry(key: part, value: copies) in kinds.entries.take(_mostKinds)) _part(part, copies)],
    pictures: [
      if (pictures)
        for (final part in shown)
          for (final behind in const [false, true])
            if (await _picture(part, fromBehind: behind) case final png?) png,
    ],
    models: [if (models && bytes <= kMostModelBytes) for (final file in files) await file.readAsBytes()],
  );
}

/// For a filament of the user's own, like [base] of the server's. [usual] is what that has.
AiRequest aboutFilament(SlicerController slicer, Filament base, Map<String, double> usual, {required String wanted, required String wish}) => AiRequest(
      job: AiJob.filament,
      printer: slicer.printer!.name,
      filament: base.name,
      wanted: wanted,
      wish: wish,
      facts: {'printer': _aboutPrinter(slicer.printer!), 'filament': _aboutFilament(base)},
      settings: [
        for (final MapEntry(key: name, value: range) in kMyFilamentRanges.entries)
          if (filamentField(name) case final about)
            AskedSetting(name: name, label: about.label, help: about.help, unit: about.unit, value: usual[name], low: range.low, high: math.min(range.high, hottestFor(slicer.printer!, name)), whole: kWholeNumbers.contains(name)),
      ],
    );

/// How hot [name] of a filament may be on [printer]. No limit for what is no temperature.
double hottestFor(PrinterDetails printer, String name) => switch (name) {
      'nozzle_c' || 'first_layer_nozzle_c' => printer.maxNozzleC,
      'bed_c' || 'first_layer_bed_c' => printer.maxBedC,
      _ => double.infinity,
    };

/// For a printer of the user's own, like [base] of the server's.
AiRequest aboutNewPrinter(PrinterDetails base, {required String wanted, required String wish}) {
  final plate = plateOf(base), usual = printerNumbers(base);
  return AiRequest(
    job: AiJob.printer,
    printer: base.name,
    wanted: wanted,
    wish: wish,
    settings: [
      AskedSetting(name: 'shape', label: 'Shape of the plate', help: '', value: plate.round ? 'round' : 'rectangle', words: kPlateShapes),
      AskedSetting(name: 'zero', label: 'Where X0 Y0 is', help: '', value: plate.zeroInCentre ? 'centre' : 'corner', words: kZeroPoints),
      for (final MapEntry(key: name, value: range) in kMyPrinterRanges.entries)
        if (printerField(name) case final about) AskedSetting(name: name, label: about.label, help: about.help, unit: about.unit, value: usual[name], low: range.low, high: range.high),
    ],
  );
}
