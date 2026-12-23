/// What is likely to go wrong with a print, what it costs, and a fix where there is one. No drawing, no state, no network.
///
/// Everything here is a prediction from rules: the words say "likely", never "will". What is unsafe or impossible is not here: the server
/// and the plate checks refuse it. A figure the server did not send never crashes and never warns.
library;

import 'dart:math' as math;

import 'slicer_api.dart';
import 'slicer_format.dart';

// ------------------------------------------------------------------------------------------------ the limits

/// Every limit there is, with where it comes from. ALL PROVISIONAL: only real prints can tell, and the owner will correct them.
abstract final class WarningLimits {
  /// Layer height as a share of the nozzle's width. "Between a quarter and three quarters of the nozzle" is common advice in printing
  /// guides; no one page was checked for it. Where lines begin to show clearly is our guess, set so that 0.28 mm on a 0.4 mm nozzle does
  /// (the example in docs/slicer-scope.md) and 0.24 mm, the Ender's own coarsest setting, does not.
  static const thinLayer = 0.25;
  static const visibleLayer = 0.65;
  static const thickLayer = 0.75;

  /// "2 walls and 10% infill: fine for a model, not for a bracket carrying weight" is the example in docs/slicer-scope.md.
  static const fewWalls = 2;
  static const littleInfill = 10.0;

  /// Below this the top has little to rest on. Our guess.
  static const saggingInfill = 10.0;

  /// Speed, as so many times the profile's own. Our guesses. Nothing has been printed faster than its profile yet.
  static const fasterRougher = 1.3;
  static const fasterWeaker = 1.75;
  static const fasterLikelyFails = 2.5;

  /// Degrees outside the range the filament's profile states before it is likely to fail. Our guess.
  static const farOutsideC = 10.0;

  /// Height over the narrowest width of the outline, and the height below which it does not matter. Our guesses.
  static const tallShare = 4.0;
  static const veryTallShare = 8.0;
  static const tallMm = 20.0;

  /// Plastics known to warp in moving air. Common knowledge; Orca's names for them, with endings such as "-CF".
  static final warps = RegExp(r'^(ABS|ASA|PA\d*|PAHT|PPA|PC)(?![A-Za-z0-9])', caseSensitive: false);

  /// The longest side of a part's footprint above which it is a large one, for warping. Our guess: nobody has printed such a plastic here yet.
  static const warpsMoreMm = 100.0;
}

// ------------------------------------------------------------------------------------------------ what comes out

enum WarningLevel {
  /// It will look different, or something is worth knowing.
  yellow('Worth knowing'),

  /// It should print, with a real cost.
  orange('Weaker or fussy'),

  /// We expect it to go wrong. Saving asks first.
  red('Likely to fail');

  const WarningLevel(this.word);

  final String word;
}

class PrintWarning {
  const PrintWarning({required this.id, required this.level, required this.title, required this.text, required this.cost, this.causes = const {}, this.fix});

  final String id;
  final WarningLevel level;

  /// A few words, for beside the result.
  final String title;
  final String text;

  /// What it costs.
  final String cost;

  /// The settings to mark, by [SettingName], or [kFilamentCause].
  final Set<String> causes;

  /// A button, and the settings it changes.
  final ({String label, Map<String, Object> changes})? fix;
}

const String kFilamentCause = 'filament';

// ------------------------------------------------------------------------------------------------ what goes in

/// A part as it stands: [narrowestMm] is the narrowest gap its outline from above fits through, not the area that touches the plate, and
/// [longestMm] the longer side of the box round that outline.
typedef PartShape = ({String name, double heightMm, double narrowestMm, double longestMm});

/// The red ones first. [settings] need not be the ones on the screen: the time slider asks about each of its stops.
List<PrintWarning> printWarnings({
  required PrinterDetails printer,
  required Filament filament,
  required SlicerDefaults defaults,
  required Map<String, Object> settings,
  List<PartShape> parts = const [],
  bool? supportsNeeded,
}) {
  final rules = _Rules(printer, filament, defaults, settings, parts);
  final found = [
    if (supportsNeeded == true && settings[SettingName.supports] == 'off') _supports,
    ...rules.shape(),
    rules.warping(),
    rules.temperature(),
    rules.speed(),
    ...rules.strength(),
    rules.layers(),
    rules.flow(),
  ].nonNulls.toList();
  return [for (final level in WarningLevel.values.reversed) ...found.where((w) => w.level == level)];
}

const PrintWarning _supports = PrintWarning(
  id: 'supports-needed',
  level: WarningLevel.red,
  title: 'supports needed',
  text: 'Supports needed: part of this has nothing under it, and would be printed in the air.',
  cost: 'Supports take more time and plastic, and leave marks where they touched.',
  causes: {SettingName.supports},
  fix: (label: 'Turn on', changes: {SettingName.supports: 'on'}),
);

/// The plastic (mm³) a line takes for each millimetre: flat, with round ends. Null for a line that is not wider than it is high.
double? plasticPerMm(double? layer, double line) => layer == null || layer <= 0 || line <= layer ? null : layer * (line - layer * (1 - math.pi / 4));

class _Rules {
  _Rules(this.printer, this.filament, this.defaults, this.settings, this.parts);

  final PrinterDetails printer;
  final Filament filament;
  final SlicerDefaults defaults;
  final Map<String, Object> settings;
  final List<PartShape> parts;

  /// Lengths and shares this close count as the same.
  static const _same = 1e-6;

  static double? _number(Map<String, Object> from, String name) {
    final value = from[name];
    return value is num && value.isFinite ? value.toDouble() : null;
  }

  double? now(String name) => _number(settings, name);
  double? usual(String name) => _number(defaults.settings, name);

  PrintWarning? layers() {
    final layer = now(SettingName.layerHeight), nozzle = printer.nozzleMm;
    if (layer == null || nozzle <= 0) return null;
    final start = printer.qualities.where((q) => q.id == printer.defaultQuality).firstOrNull?.layerHeightMm ?? usual(SettingName.layerHeight);
    if (start == null) return null;
    // The maker offers this height for this nozzle: not one to call too thin, or weak.
    final offered = printer.qualities.any((q) => (q.layerHeightMm - layer).abs() < 0.001);
    final share = layer / nozzle, height = '${formatNumber(layer)} mm';
    final back = (label: 'Use ${formatNumber(start)} mm', changes: {SettingName.layerHeight: start});
    if (layer > start + 0.001) {
      if (share > WarningLimits.thickLayer + _same && !offered) {
        return PrintWarning(
          id: 'thick-layers',
          level: WarningLevel.orange,
          title: 'thick layers',
          text: 'Layers of $height are thick for a ${formatNumber(nozzle)} mm nozzle.',
          cost: 'The layers are likely to hold together less well, and their lines will be easy to see.',
          causes: const {SettingName.layerHeight},
          fix: back,
        );
      }
      if (share > WarningLimits.visibleLayer + _same) {
        return PrintWarning(
          id: 'thick-layers',
          level: WarningLevel.yellow,
          title: 'visible layer lines',
          text: 'Layer lines will be easier to see ($height).',
          cost: 'Quicker, but rougher on slopes and curves.',
          causes: const {SettingName.layerHeight},
          fix: back,
        );
      }
    }
    if (share < WarningLimits.thinLayer - _same && layer < start - 0.001 && !offered) {
      return PrintWarning(
        id: 'thin-layers',
        level: WarningLevel.orange,
        title: 'very thin layers',
        text: 'Layers of $height are thin for a ${formatNumber(nozzle)} mm nozzle.',
        cost: 'Much slower, and the nozzle is more likely to clog or the first layers to go wrong.',
        causes: const {SettingName.layerHeight},
        fix: back,
      );
    }
    return null;
  }

  /// Nothing is said about what is no weaker than the profile.
  List<PrintWarning> strength() {
    final walls = now(SettingName.walls)?.round(), infill = now(SettingName.infill);
    final usualWalls = usual(SettingName.walls)?.round(), usualInfill = usual(SettingName.infill);
    if (walls == null || infill == null || usualWalls == null || usualInfill == null) return const [];
    final fewer = walls < usualWalls, less = infill < usualInfill - _same;
    String count(int walls) => '$walls ${walls == 1 ? 'wall' : 'walls'}';
    final out = [
      if (fewer && walls <= 1)
        PrintWarning(
          id: 'one-wall',
          level: WarningLevel.orange,
          title: 'only one wall',
          text: 'The outside is only one line thick.',
          cost: 'It breaks easily, and what is inside may show through.',
          causes: const {SettingName.walls},
          fix: (label: 'Use ${count(usualWalls)}', changes: {SettingName.walls: usualWalls}),
        ),
      if (less && infill < WarningLimits.saggingInfill - _same)
        PrintWarning(
          id: 'little-infill',
          level: WarningLevel.orange,
          title: infill == 0 ? 'hollow inside' : 'little infill',
          text: infill == 0 ? 'There is nothing inside for the top to rest on.' : 'With ${formatNumber(infill)}% infill the top has little to rest on.',
          cost: 'Flat tops are likely to sag, and the part is weaker.',
          causes: const {SettingName.infill},
          fix: (label: 'Use ${formatNumber(usualInfill)}%', changes: {SettingName.infill: usualInfill}),
        ),
    ];
    if (out.isEmpty && (fewer || less) && walls <= WarningLimits.fewWalls && infill <= WarningLimits.littleInfill + _same) {
      out.add(PrintWarning(
        id: 'weak',
        level: WarningLevel.orange,
        title: 'a weak part',
        text: '${count(walls)} and ${formatNumber(infill)}% infill: fine for a model, not for a part that carries weight.',
        cost: 'Quicker and lighter, but weaker.',
        causes: {if (fewer) SettingName.walls, if (less) SettingName.infill},
        fix: (label: 'Make it stronger', changes: {if (fewer) SettingName.walls: usualWalls, if (less) SettingName.infill: usualInfill}),
      ));
    }
    return out;
  }

  PrintWarning? speed() {
    final speed = now(SettingName.speed), own = usual(SettingName.speed);
    if (speed == null || own == null || own <= 0) return null;
    final times = speed / own;
    final level = switch (times) {
      > WarningLimits.fasterLikelyFails + _same => WarningLevel.red,
      > WarningLimits.fasterWeaker + _same => WarningLevel.orange,
      > WarningLimits.fasterRougher + _same => WarningLevel.yellow,
      _ => null,
    };
    if (level == null) return null;
    return PrintWarning(
      id: 'fast',
      level: level,
      title: level == WarningLevel.yellow ? 'faster than usual' : 'much faster than usual',
      text: '${formatNumber(speed)} mm/s is ${formatNumber(times, decimals: 1)} times the speed of this printer\'s own settings.',
      cost: switch (level) {
        WarningLevel.yellow => 'The surface is likely to be a little rougher.',
        WarningLevel.orange => 'Rougher corners, and layers that hold together less well. The time saved may be small.',
        WarningLevel.red => 'The printer may shake, skip, or leave gaps. The time saved may be small.',
      },
      causes: const {SettingName.speed},
      fix: (label: 'Use ${formatNumber(own)} mm/s', changes: {SettingName.speed: own}),
    );
  }

  /// Not a danger: Orca itself slows down to what the filament's profile allows (seen in its G-code, 23 Dec 2026).
  /// Many fast printers' own speeds ask for more than that, so only asking for more than they do counts.
  PrintWarning? flow() {
    final most = defaults.maxFlowMm3S, speed = now(SettingName.speed), ownSpeed = usual(SettingName.speed);
    final line = defaults.wallLineMm, perMm = plasticPerMm(now(SettingName.layerHeight), line), ownPerMm = plasticPerMm(usual(SettingName.layerHeight), line);
    if (most == null || most <= 0 || speed == null || ownSpeed == null || perMm == null || ownPerMm == null) return null;
    final own = ownSpeed * ownPerMm;
    if (speed * perMm <= math.max(most, own) * (1 + _same)) return null;
    final held = (most / perMm).round();
    final to = math.max(1.0, (math.max(most, own) / perMm).floorToDouble());
    return PrintWarning(
      id: 'flow',
      level: WarningLevel.yellow,
      title: 'faster than the plastic melts',
      text: 'This filament melts at up to ${formatNumber(most, decimals: 1)} mm³ a second, so the slicer holds the speed to about $held mm/s.',
      cost: 'Asking for more saves little or no time.',
      causes: const {SettingName.speed},
      fix: (label: 'Use ${formatNumber(to)} mm/s', changes: {SettingName.speed: to}),
    );
  }

  PrintWarning? temperature() {
    final heat = now(SettingName.nozzle), own = usual(SettingName.nozzle), given = (filament.nozzleLowC, filament.nozzleHighC);
    // The server gives a filament with no range of its own the same figure twice.
    if (heat == null || own == null || given.$1 == null || given.$2 == null || given.$1! >= given.$2!) return null;
    // Some profiles print outside their own range: what they do is never odd.
    final low = math.min(given.$1!, own), high = math.max(given.$2!, own);
    final outside = math.max(low - heat, heat - high);
    if (outside <= 0) return null;
    final cold = heat < low;
    return PrintWarning(
      id: 'temperature',
      level: outside > WarningLimits.farOutsideC ? WarningLevel.red : WarningLevel.orange,
      title: cold ? 'nozzle too cold' : 'nozzle too hot',
      text: '${formatNumber(heat)} °C is outside what this filament is meant for (${formatNumber(low)} to ${formatNumber(high)} °C).',
      cost: cold ? 'The layers may not hold together, and the nozzle may jam.' : 'Likely to string and droop, and the plastic may burn in the nozzle.',
      causes: const {SettingName.nozzle},
      fix: (label: 'Use ${formatNumber(own)} °C', changes: {SettingName.nozzle: own}),
    );
  }

  /// Only for what is known of a part from above. Thin walls inside a part would need every triangle measured against the others, so
  /// they are not looked for.
  List<PrintWarning> shape() {
    String name(PartShape part) => parts.length > 1 ? part.name : 'This part';
    final thin = parts.where((p) => p.narrowestMm > 0 && p.narrowestMm < printer.nozzleMm - _same).firstOrNull;
    double share(PartShape p) => p.narrowestMm > 0 && p.heightMm > WarningLimits.tallMm + _same ? p.heightMm / p.narrowestMm : 0;
    final tall = parts.fold<PartShape?>(null, (most, p) => most == null || share(p) > share(most) ? p : most);
    return [
      if (thin != null)
        PrintWarning(
          id: 'thinner-than-nozzle',
          level: WarningLevel.red,
          title: 'thinner than the nozzle',
          text: '${name(thin)} is ${formatNumber(thin.narrowestMm)} mm thin this way up, and the nozzle is ${formatNumber(printer.nozzleMm)} mm.',
          cost: 'Some or all of it is likely to be left out. Lay it flat, or use a finer nozzle.',
        ),
      if (tall != null && share(tall) > WarningLimits.tallShare + _same && settings[SettingName.bedGrip] == 'off')
        PrintWarning(
          id: 'tall-and-narrow',
          level: share(tall) > WarningLimits.veryTallShare + _same ? WarningLevel.red : WarningLevel.orange,
          title: 'tall and narrow',
          text: '${name(tall)} is tall and narrow, with nothing extra to hold it to the plate.',
          cost: 'It may come loose half way. Bed grip prints a thin rim round it, which you peel off afterwards.',
          causes: const {SettingName.bedGrip},
          fix: (label: 'Turn bed grip on', changes: {SettingName.bedGrip: 'on'}),
        ),
    ];
  }

  /// Never red, and the same on every printer: printing these without a box round it is allowed (the owner, 23 Dec 2026, UX-8).
  PrintWarning? warping() {
    if (!WarningLimits.warps.hasMatch(filament.type)) return null;
    final large = parts.any((p) => p.longestMm > WarningLimits.warpsMoreMm + _same), noGrip = settings[SettingName.bedGrip] == 'off';
    return PrintWarning(
      id: 'warping',
      level: large ? WarningLevel.orange : WarningLevel.yellow,
      title: large ? '${filament.type} is likely to warp' : '${filament.type} may warp',
      text: '${filament.type} shrinks as it cools, so an enclosed printer is recommended. '
          '${large ? 'A part this large is more likely to suffer without one.' : 'Small parts usually suffer less.'}',
      cost: 'Corners may lift and layers may split. Without an enclosure, bed grip and a place with no moving air help.',
      causes: {kFilamentCause, if (noGrip) SettingName.bedGrip},
      fix: noGrip ? (label: 'Turn bed grip on', changes: {SettingName.bedGrip: 'on'}) : null,
    );
  }
}
