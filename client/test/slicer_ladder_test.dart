// The time slider's ladders: what every stop is, for real printers' figures, and the sums behind "about" and a typed time.
//
// `backend/tests/data/slicer/ladders.json` holds five printers' own figures as the server gives them, and what the ladders make of them.
// The backend's tests check that the server still gives those figures and accepts every stop, and slice the Ender's for real. After a
// change to a ladder: `DIDSA_WRITE_LADDERS=1 flutter test test/slicer_ladder_test.dart`, then run those tests.
import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/slicer/print_warnings.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/time_ladder.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Case = ({String name, double nozzle, SlicerDefaults defaults, Map<String, dynamic> ladders});

void main() {
  final file = File('../backend/tests/data/slicer/ladders.json');
  final json = jsonDecode(file.readAsStringSync()) as List;

  List<LadderStop> ladder(PrintPriority priority, _Case on, [Map<String, Object> locked = const {}]) =>
      printLadder(priority: priority, nozzleMm: on.nozzle, defaults: on.defaults, locked: locked);

  _Case read(Map<String, dynamic> of) => (
        name: of['printer'] as String,
        nozzle: (of['nozzle_mm'] as num).toDouble(),
        defaults: SlicerDefaults.fromJson(of['defaults'] as Map<String, dynamic>),
        ladders: of['ladders'] as Map<String, dynamic>,
      );

  if (Platform.environment['DIDSA_WRITE_LADDERS'] == '1') {
    for (final printer in json.cast<Map<String, dynamic>>()) {
      printer['ladders'] = {
        for (final p in PrintPriority.values) p.name: [for (final stop in ladder(p, read(printer))) stop.settings],
      };
    }
    file.writeAsStringSync('${const JsonEncoder.withIndent(' ').convert(json)}\n');
  }

  final cases = [for (final of in json) read(of as Map<String, dynamic>)];
  final ender = cases.first;
  double of(LadderStop stop, String name) => (stop.settings[name]! as num).toDouble();

  test('the stops of five real printers are as the backend tests them', () {
    expect(cases.map((c) => c.nozzle), containsAll([0.2, 0.4, 0.8]));
    for (final c in cases) {
      for (final p in PrintPriority.values) {
        expect([for (final stop in ladder(p, c)) stop.settings], c.ladders[p.name], reason: '${c.name}, ${p.name}');
      }
    }
  });

  test('the middle is the profile, and there are eight stops on the Ender', () {
    for (final c in cases) {
      for (final p in PrintPriority.values) {
        final stops = ladder(p, c), middle = stops.singleWhere((s) => s.rung == 0);
        expect(middle.settings, {for (final name in kLadderSettings) name: c.defaults.settings[name]});
        if (c == ender) expect(stops.map((s) => s.rung), [-3, -2, -1, 0, 1, 2, 3, 4]);
        expect(stops.first.rung, lessThan(0));
        expect(stops.last.rung, greaterThan(0));
      }
    }
  });

  /// Every way of locking none to all four of the settings, at values a user may well type.
  Iterable<Map<String, Object>> locks() sync* {
    const typed = <String, Object>{SettingName.layerHeight: 0.18, SettingName.speed: 40.0, SettingName.walls: 5, SettingName.infill: 33.0};
    for (var which = 0; which < 16; which++) {
      yield {for (final (i, e) in typed.entries.indexed) if (which >> i & 1 == 1) e.key: e.value};
    }
  }

  test('every setting only ever moves one way along a ladder, whatever is locked, so the times stay in order', () {
    for (final c in cases) {
      for (final p in PrintPriority.values) {
        for (final locked in locks()) {
          final stops = ladder(p, c, locked);
          expect(stops, isNotEmpty);
          for (var i = 1; i < stops.length; i++) {
            final before = stops[i - 1], after = stops[i];
            expect(after.rung, greaterThan(before.rung));
            expect(of(after, SettingName.layerHeight), greaterThanOrEqualTo(of(before, SettingName.layerHeight)));
            expect(of(after, SettingName.speed), greaterThanOrEqualTo(of(before, SettingName.speed)));
            expect(of(after, SettingName.walls), lessThanOrEqualTo(of(before, SettingName.walls)));
            expect(of(after, SettingName.infill), lessThanOrEqualTo(of(before, SettingName.infill)));
            expect(after.settings, isNot(before.settings), reason: 'no two stops are the same');
          }
          for (final stop in stops) {
            for (final e in locked.entries) {
              expect(stop.settings[e.key], e.value);
            }
          }
        }
        expect(ladder(p, c, locks().last), hasLength(1), reason: 'all of them locked');
      }
    }
  });

  test('odd profiles: one wall, no infill, layers as thick as they go, a slow printer, missing figures', () {
    _Case odd(Map<String, Object> settings, {double nozzle = 0.4, double? flow, double? fastest}) => (
          name: 'odd',
          nozzle: nozzle,
          defaults: SlicerDefaults(settings: {...ender.defaults.settings, ...settings}, wallLineMm: nozzle * 1.05, filamentGCm3: 1.24, maxFlowMm3S: flow, maxSpeedMmS: fastest),
          ladders: const {},
        );
    for (final p in PrintPriority.values) {
      expect(ladder(p, odd({SettingName.walls: 1})).where((s) => s.rung >= 0).map((s) => s.settings[SettingName.walls]).toSet(), {1});
      expect(ladder(p, odd({SettingName.infill: 0.0})).where((s) => s.rung >= 0).map((s) => s.settings[SettingName.infill]).toSet(), {0.0});
      expect(ladder(p, odd({SettingName.walls: 9})).map((s) => of(s, SettingName.walls)), everyElement(inInclusiveRange(1, 10)));
      expect(ladder(p, odd({SettingName.layerHeight: 0.32})).where((s) => s.rung >= 0).map((s) => of(s, SettingName.layerHeight)).toSet(), {0.32});
      expect(ladder(p, odd({SettingName.speed: 90.0}, fastest: 100)).map((s) => of(s, SettingName.speed)), everyElement(inInclusiveRange(90, 100)));
      expect(ladder(p, odd({SettingName.speed: 90.0}, flow: 4)).map((s) => of(s, SettingName.speed)).toSet(), {90.0}, reason: 'its own speed is more than melts');
      expect(printLadder(priority: p, nozzleMm: 0.4, defaults: const SlicerDefaults(settings: {}, wallLineMm: 0.42, filamentGCm3: 1.24)), isEmpty);
    }
  });

  test('only what the brief allows is red: nothing on the Ender', () {
    const printer = PrinterDetails(
      id: 'p', maker: 'Creality', name: 'Creality Ender-3 V2 Neo 0.4 nozzle', nozzleMm: 0.4, outline: [], excluded: [], heightMm: 250, maxNozzleC: 260, maxBedC: 100, //
      limitsConfirmed: true, qualities: [PrintQuality(id: 'q', name: 'q', layerHeightMm: 0.2)], defaultQuality: 'q',
    );
    for (final p in PrintPriority.values) {
      for (final stop in ladder(p, ender)) {
        final found = printWarnings(
          printer: printer,
          filament: const Filament(id: 'f', name: 'PLA', type: 'PLA', nozzleLowC: 190, nozzleHighC: 230),
          defaults: ender.defaults,
          settings: {...ender.defaults.settings, ...stop.settings},
        );
        expect(found.where((w) => w.level == WarningLevel.red), isEmpty, reason: '${p.name} ${stop.rung}');
        if (stop.rung <= 0) expect(found, isEmpty, reason: '${p.name} ${stop.rung}');
        expect(found.map((w) => w.id), isNot(contains('flow')));
      }
    }
  });

  group('times', () {
    final stops = ladder(PrintPriority.balanced, ender);

    test('none known: none given', () => expect(stopTimes(stops, const {}, ender.defaults), everyElement(isNull)));

    test('one known: the rest in order, and not far from what Orca says', () {
      final about = stopTimes(stops, {3: 98}, ender.defaults);
      expect(about[3], 98);
      const orca = [149.8, 131.6, 117.5, 98.0, 88.5, 73.6, 65.4, 59.2]; // the bracket, minutes, 23 Dec 2026
      for (final (i, minutes) in orca.indexed) {
        expect(about[i], closeTo(minutes, minutes * 0.12));
        if (i > 0) expect(about[i]!, lessThan(about[i - 1]!));
      }
    });

    test('between two that are known: between them, whatever they are', () {
      final about = stopTimes(stops, {0: 20.7, 7: 20.0}, ender.defaults);
      expect(about.sublist(1, 7), everyElement(inInclusiveRange(20.0, 20.7)));
    });

    test('a typed time: the nearest stop, and whether it can be reached', () {
      const times = <double?>[200, 150, 100, 60];
      expect(stopFor(110, times), (index: 2, reach: TargetReach.reached));
      expect(stopFor(59, times), (index: 3, reach: TargetReach.reached));
      expect(stopFor(50, times), (index: 3, reach: TargetReach.tooFast));
      expect(stopFor(300, times), (index: 0, reach: TargetReach.tooSlow));
      expect(stopFor(300, const [null, null]), isNull);
    });
  });
}
