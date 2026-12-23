/// The print time slider's stops: which settings change, and in what order, to make a print quicker or finer. No drawing, no state, no
/// network.
///
/// Each of [PrintPriority] has a ladder of eight rungs, and the one in the middle is the printer's own profile, exactly. The others are
/// changes to that profile, so a ladder works for any printer. **Along a ladder every setting only ever moves one way,** so its times stay
/// in order whichever settings are locked. Supports, bed grip and temperatures are never moved: no rung here needs another temperature.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show mapEquals;

import 'print_warnings.dart' show WarningLimits, plasticPerMm;
import 'slicer_api.dart';

/// What to give up last. The names are saved on the device.
enum PrintPriority {
  balanced('Balanced', 'Gives up a little of everything.', 'Finer'),
  looks('Looks', 'Keeps the layers thin for as long as it can. The inside gets lighter first.', 'Finer'),
  strength('Strength', 'Keeps every wall and all the infill. The layers get thicker instead.', 'Stronger'),
  leastPlastic('Least plastic', 'Leaves plastic out before anything else.', 'Finer');

  const PrintPriority(this.label, this.help, this.slowEnd);

  final String label;
  final String help;

  /// What the slow end of its ladder is.
  final String slowEnd;
}

/// The settings a ladder moves.
const Set<String> kLadderSettings = {SettingName.layerHeight, SettingName.speed, SettingName.walls, SettingName.infill};

/// Infill, from the profile's own. On the usual 15%: 40, 25, 15, 10 and 5.
enum _Infill {
  much,
  more,
  usual,
  less,
  little;

  double of(double own) => switch (this) {
        much => math.min(own + 25, 100),
        more => math.min(own + 10, 100),
        usual => own,
        less => math.max(math.min(own, WarningLimits.littleInfill), (own * 2 / 3).roundToDouble()),
        little => math.max(math.min(own, 5), (own / 3).roundToDouble()),
      };
}

/// Layer height and speed as so many times the profile's own, and walls as so many more or fewer.
typedef _Rung = ({double layer, double speed, int walls, _Infill infill});

const _Rung _usual = (layer: 1, speed: 1, walls: 0, infill: _Infill.usual);
const List<_Rung> _thinner = [
  (layer: 0.6, speed: 1, walls: 0, infill: _Infill.usual),
  (layer: 0.7, speed: 1, walls: 0, infill: _Infill.usual),
  (layer: 0.8, speed: 1, walls: 0, infill: _Infill.usual),
];

/// How many rungs are slower than the profile.
const int _slower = 3;

/// Slowest first. What each comes to on real parts is in `backend/tests/data/slicer/ladders.json` and the test beside it. None is faster
/// than twice the profile: three times saves next to nothing more (docs/slicer-scope.md, section 6), and is likely to fail.
const Map<PrintPriority, List<_Rung>> _ladders = {
  PrintPriority.balanced: [
    ..._thinner,
    _usual,
    (layer: 1.2, speed: 1, walls: 0, infill: _Infill.usual),
    (layer: 1.2, speed: 1.3, walls: 0, infill: _Infill.less),
    (layer: 1.4, speed: 1.5, walls: 0, infill: _Infill.less),
    (layer: 1.4, speed: 2, walls: -1, infill: _Infill.less),
  ],
  PrintPriority.looks: [
    ..._thinner,
    _usual,
    (layer: 1, speed: 1.2, walls: 0, infill: _Infill.less),
    (layer: 1, speed: 1.3, walls: -1, infill: _Infill.less),
    (layer: 1.2, speed: 1.3, walls: -1, infill: _Infill.less),
    (layer: 1.2, speed: 1.5, walls: -1, infill: _Infill.little),
  ],
  PrintPriority.strength: [
    (layer: 1, speed: 1, walls: 2, infill: _Infill.much),
    (layer: 1, speed: 1, walls: 1, infill: _Infill.more),
    (layer: 1, speed: 1, walls: 1, infill: _Infill.usual),
    _usual,
    (layer: 1.2, speed: 1, walls: 0, infill: _Infill.usual),
    (layer: 1.2, speed: 1.3, walls: 0, infill: _Infill.usual),
    (layer: 1.4, speed: 1.3, walls: 0, infill: _Infill.usual),
    (layer: 1.4, speed: 2, walls: 0, infill: _Infill.usual),
  ],
  PrintPriority.leastPlastic: [
    ..._thinner,
    _usual,
    (layer: 1, speed: 1, walls: 0, infill: _Infill.less),
    (layer: 1, speed: 1, walls: -1, infill: _Infill.less),
    (layer: 1, speed: 1, walls: -1, infill: _Infill.little),
    (layer: 1, speed: 1.5, walls: -1, infill: _Infill.little),
  ],
};

/// The slowest and the fastest rung there are. 0 is the profile.
const int kSlowestRung = -_slower;
const int kFastestRung = 4;

class LadderStop {
  const LadderStop({required this.rung, required this.settings});

  /// From [kSlowestRung] to [kFastestRung]; 0 is the printer's own profile. Stays the same when other stops fall away.
  final int rung;

  /// All of [kLadderSettings], the locked ones as they were given.
  final Map<String, Object> settings;
}

double _hundredths(double value) => (value * 100).roundToDouble() / 100;

/// The stops, slowest first. Those that would come to the same settings are one stop, so with everything in [locked] there is only one.
/// Empty when the server did not give a profile's figures.
List<LadderStop> printLadder({
  required PrintPriority priority,
  required double nozzleMm,
  required SlicerDefaults defaults,
  Map<String, Object> locked = const {},
}) {
  double? own(String name) => switch (defaults.settings[name]) { final num n when n.isFinite && n >= 0 => n.toDouble(), _ => null };
  final ownLayer = own(SettingName.layerHeight), ownSpeed = own(SettingName.speed), ownWalls = own(SettingName.walls)?.round(), ownInfill = own(SettingName.infill);
  if (ownLayer == null || ownSpeed == null || ownWalls == null || ownInfill == null) return const [];

  // As thick and as thin as the warnings leave unremarked or call only "visible". The epsilon: 0.7 * 0.2 is a hair under 0.14.
  final thickest = math.max(ownLayer, (nozzleMm * 0.7 * 100 + 1e-6).floorToDouble() / 100);
  final thinnest = math.min(ownLayer, math.max(0.04, (nozzleMm * WarningLimits.thinLayer * 100 - 1e-6).ceilToDouble() / 100));

  final stops = <LadderStop>[];
  var speed = 0.0;
  for (final (i, rung) in _ladders[priority]!.indexed) {
    final layer = rung.layer == 1 ? ownLayer : _hundredths(ownLayer * rung.layer).clamp(thinnest, thickest);
    // No faster than the printer goes, or than its nozzle can melt this filament: the slicer would hold it back.
    final laid = plasticPerMm(switch (locked[SettingName.layerHeight]) { final num n => n.toDouble(), _ => layer }, defaults.wallLineMm);
    final melts = switch (defaults.maxFlowMm3S) { final most? when laid != null => most / laid, _ => double.infinity };
    final most = [defaults.maxSpeedMmS ?? double.infinity, melts, ownSpeed * rung.speed].reduce(math.min).floorToDouble();
    speed = math.max(speed, math.max(ownSpeed, most));
    final settings = <String, Object>{
      SettingName.layerHeight: layer,
      SettingName.speed: speed,
      // One wall is weak and shows what is inside: never taken down to that.
      SettingName.walls: rung.walls < 0 ? math.max(ownWalls + rung.walls, math.min(ownWalls, 2)) : math.min(ownWalls + rung.walls, math.max(ownWalls, 10)),
      SettingName.infill: rung.infill.of(ownInfill),
      for (final name in kLadderSettings)
        if (locked[name] case final value?) name: value,
    };
    final stop = LadderStop(rung: i - _slower, settings: settings);
    if (stops.isEmpty || !mapEquals(stops.last.settings, settings)) {
      stops.add(stop);
    } else if (stop.rung <= 0) {
      stops.last = stop; // of several the same, the one nearest the profile
    }
  }
  return stops;
}

// ------------------------------------------------------------------------------------------------ times

/// About how long [settings] take beside others for the same part. The weights are from the times of docs/slicer-scope.md, section 6.
double _weight(Map<String, Object> settings, SlicerDefaults defaults) {
  double of(Map<String, Object> from, String name) => (from[name] as num).toDouble();
  final own = defaults.settings;
  final layer = of(settings, SettingName.layerHeight) / of(own, SettingName.layerHeight);
  final speed = of(settings, SettingName.speed) / of(own, SettingName.speed);
  final walls = of(settings, SettingName.walls) - of(own, SettingName.walls);
  final infill = of(settings, SettingName.infill) - of(own, SettingName.infill);
  return math.pow(layer, -0.8) * (1 - 0.35 * (1 - 1 / speed)) * math.exp(0.08 * walls + 0.011 * infill);
}

/// The seconds of every stop: the [known] ones as they are, by index, and the rest worked out from those. All null when none is known.
List<double?> stopTimes(List<LadderStop> stops, Map<int, double> known, SlicerDefaults defaults) {
  if (known.isEmpty) return List.filled(stops.length, null);
  final weights = [for (final stop in stops) _weight(stop.settings, defaults)];
  final sure = known.keys.toList()..sort();
  // How far out the weights are at a known stop.
  double off(int i) => math.log(known[i]! / weights[i]);
  return [
    for (var i = 0; i < stops.length; i++)
      if (known[i] case final seconds?)
        seconds
      else
        () {
          final before = sure.where((k) => k < i).lastOrNull, after = sure.where((k) => k > i).firstOrNull;
          if (before == null || after == null) return weights[i] * math.exp(off(before ?? after!));
          final share = (i - before) / (after - before);
          final about = weights[i] * math.exp(off(before) * (1 - share) + off(after) * share);
          return about.clamp(math.min(known[before]!, known[after]!), math.max(known[before]!, known[after]!)).toDouble();
        }(),
  ];
}

/// How near a time asked for has to be to one of the ends to count as reached.
const double _nearEnough = 0.03;

enum TargetReach { reached, tooFast, tooSlow }

/// The stop nearest to [seconds], and whether that is within what the ladder can do. Null when no time is known.
({int index, TargetReach reach})? stopFor(double seconds, List<double?> times) {
  int? best;
  for (final (i, time) in times.indexed) {
    if (time != null && (best == null || (time - seconds).abs() < (times[best]! - seconds).abs())) best = i;
  }
  if (best == null) return null;
  final sure = times.nonNulls;
  final reach = seconds < sure.reduce(math.min) * (1 - _nearEnough)
      ? TargetReach.tooFast
      : seconds > sure.reduce(math.max) * (1 + _nearEnough)
          ? TargetReach.tooSlow
          : TargetReach.reached;
  return (index: best, reach: reach);
}
