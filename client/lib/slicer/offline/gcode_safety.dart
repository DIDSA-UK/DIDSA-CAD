/// The app's own check of a file for the printer, before it is offered for saving. It reads the text and trusts nobody, the app's own writer
/// (`printer_code.dart`) included. It knows only what that writer writes: **any other command is refused**, whatever it does.
///
/// Not to be confused with the reader that draws the layers (`gcode_layers.dart`), which makes the best of whatever it finds.
library;

import 'dart:math' as math;

import '../my_profiles.dart' show kHardestBedC, kHardestNozzleC;
import '../slicer_format.dart' show formatNumber;
import 'print_clock.dart';

/// Must be the last line: a file that was cut off does not have it.
const String kLastLine = '; end of print';

/// What the printer can take. Built from the printer that was chosen, and never above what any printer may do.
class SafetyLimits {
  SafetyLimits({
    required this.width,
    required this.depth,
    required this.height,
    required double nozzleC,
    required double bedC,
    required this.speedMmS,
    required this.accelerationMmS2,
    required this.nozzleMm,
    required this.retractionMm,
    required this.retractionSpeedMmS,
  })  : nozzleC = math.min(nozzleC, kHardestNozzleC),
        bedC = math.min(bedC, kHardestBedC) {
    for (final limit in [width, depth, height, nozzleC, bedC, speedMmS, accelerationMmS2, nozzleMm, retractionMm, retractionSpeedMmS]) {
      if (!limit.isFinite || limit < 0) throw ArgumentError.value(limit, 'limit');
    }
  }

  final double width, depth, height, nozzleC, bedC, speedMmS, accelerationMmS2, nozzleMm;

  /// How far and how fast the filament is pulled back at most.
  final double retractionMm, retractionSpeedMmS;
}

class UnsafeGcode implements Exception {
  const UnsafeGcode(this.line, this.why);

  /// From 1. 0 when it is about the whole file.
  final int line;

  /// For the user, after "The file".
  final String why;

  @override
  String toString() => line == 0 ? why : '$why (line $line)';
}

/// What a file that passed comes to, counted from its own lines.
class FileSums {
  const FileSums({required this.seconds, required this.filamentMm, required this.lines});

  final double seconds;
  final double filamentMm;
  final int lines;
}

/// Plastic below this is too stiff to push, and grinds the filament away.
const double _coldestC = 150;

/// So many degrees more are no reason to stop and wait in the middle of a print.
const double kNoNeedToWaitC = 15;

/// Room for rounding, in mm.
const double _slack = 0.01;

final RegExp _word = RegExp(r'^([A-Z])(-?\d{1,7}(?:\.\d{1,6})?)$');

/// What each command may say. `G1`'s words may be left out, all others are exactly these.
const Map<String, String> _known = {
  'G0': 'XYZEF', 'G1': 'XYZEF', //
  'G21': '', 'G90': '', 'M83': '', 'G28': '', 'G29': '', 'G92': 'E', //
  'M104': 'S', 'M109': 'S', 'M140': 'S', 'M190': 'S', 'M106': 'S', 'M107': '', //
  'M204': 'PT', 'M220': 'S', 'M221': 'S', 'M84': '',
};

/// Reads the whole file. Throws [UnsafeGcode] at the first thing that is not right.
FileSums checkGcode(Iterable<String> lines, SafetyLimits limits) => _Check(limits).read(lines);

class _Check {
  _Check(this.limits) : clock = PrintClock(limits.accelerationMmS2);

  final SafetyLimits limits;
  final PrintClock clock;
  int line = 0;

  bool millimetres = false, fromCorner = false, filamentAsWritten = false, plainSpeed = false, plainFlow = false;
  bool homed = false, motorsOff = false, accelerationSet = false;
  double? x, y, z, speed;
  double nozzle = 0, bed = 0; // what they are told to be
  double? nozzleWaited, bedWaited; // and what was last waited for
  double pulledBack = 0;
  double printedTo = 0; // the highest line so far, in mm above the plate
  double used = 0;
  bool fan = false, ended = false;

  Never no(String why) => throw UnsafeGcode(line, why);

  FileSums read(Iterable<String> lines) {
    for (final text in lines) {
      line++;
      if (ended) {
        if (text.trim().isEmpty) continue;
        no('goes on after its end');
      }
      if (text == kLastLine) {
        ended = true;
        continue;
      }
      _line(text);
    }
    final count = line;
    line = 0;
    if (!ended) no('is cut off before its end');
    if (nozzle != 0 || bed != 0) no('leaves a heater on');
    if (fan) no('leaves the fan on');
    if (!motorsOff) no('leaves the motors on');
    if (used <= 0) no('prints nothing');
    return FileSums(seconds: clock.finish(), filamentMm: used, lines: count);
  }

  void _line(String text) {
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (c < 0x20 || c > 0x7e) no('has a sign in it that no printer knows');
    }
    if (text.length > 120) no('has a line that is too long');
    final comment = text.indexOf(';');
    final code = (comment < 0 ? text : text.substring(0, comment)).trim();
    if (code.isEmpty) return;
    final words = code.split(' ');
    final name = words.first, may = _known[name];
    if (may == null) no('has a command this app does not allow: ${name.length > 12 ? name.substring(0, 12) : name}');
    final given = <String, double>{};
    for (final word in words.skip(1)) {
      final found = _word.firstMatch(word);
      if (found == null || !may.contains(found[1]!) || given.containsKey(found[1])) no('has a $name command that cannot be read');
      given[found[1]!] = double.parse(found[2]!);
    }
    if (name == 'G0' || name == 'G1') return _move(given);
    if (given.length != may.length) no('has a $name command with something missing');
    if (motorsOff) no('goes on after the motors are off');
    _command(name, given);
  }

  void _command(String name, Map<String, double> given) {
    final s = given['S'];
    switch (name) {
      case 'G21':
        millimetres = true;
      case 'G90':
        fromCorner = true;
      case 'M83':
        filamentAsWritten = true;
      case 'M220':
        if (s != 100) no('changes the speed of everything');
        plainSpeed = true;
      case 'M221':
        if (s != 100) no('changes the flow of everything');
        plainFlow = true;
      case 'G92':
        // Only the filament, which is counted move by move and has no place. Any other would move the edges of the plate.
        if (given['E'] != 0) no('moves the zero point');
      case 'G28':
        if (used > 0) no('homes in the middle of the print');
        homed = true;
        x = y = z = null;
      case 'G29':
        if (!homed) no('measures the plate before it homes');
        if (used > 0) no('measures the plate in the middle of the print');
        x = y = z = null;
      case 'M104' || 'M109':
        if (s! < 0 || s > limits.nozzleC) no('heats the nozzle to ${formatNumber(s)} °C, and this printer may go to ${formatNumber(limits.nozzleC)}');
        if (name == 'M109' && s < _coldestC) no('waits for a cold nozzle');
        nozzle = s;
        if (name == 'M109') nozzleWaited = s;
      case 'M140' || 'M190':
        if (s! < 0 || s > limits.bedC) no('heats the plate to ${formatNumber(s)} °C, and this printer may go to ${formatNumber(limits.bedC)}');
        bed = s;
        if (name == 'M190') bedWaited = s;
      case 'M106':
        if (s! < 0 || s > 255) no('sets the fan to something it does not have');
        fan = s > 0;
      case 'M107':
        fan = false;
      case 'M204':
        final p = given['P']!, t = given['T']!;
        if (p < 1 || t < 1 || p > limits.accelerationMmS2 || t > limits.accelerationMmS2) no('speeds up harder than this printer may');
        accelerationSet = true;
        clock.acceleration = p;
      case 'M84':
        motorsOff = true;
    }
  }

  /// Hot enough to push filament. It may be told to go a little hotter on the way without waiting again.
  bool get nozzleReady => nozzle >= _coldestC && nozzleWaited != null && nozzle <= nozzleWaited! + kNoNeedToWaitC;
  bool get bedReady => bedWaited != null && bed <= bedWaited! + kNoNeedToWaitC;

  void _move(Map<String, double> to) {
    if (motorsOff) no('moves after the motors are off');
    if (!millimetres || !fromCorner || !filamentAsWritten || !plainSpeed || !plainFlow) no('moves before it says in what units');
    if (!homed) no('moves before it homes');
    if (!accelerationSet && to.containsKey('X')) no('moves before it says how hard to speed up');
    if (to['F'] case final f?) {
      if (f <= 0 || f > limits.speedMmS * 60 + 0.5 && f > limits.retractionSpeedMmS * 60 + 0.5) no('moves faster than this printer may');
      speed = f / 60;
    }
    final mmS = speed ?? no('moves before it says how fast');
    final push = to['E'];
    final toX = to['X'] ?? x, toY = to['Y'] ?? y, toZ = to['Z'] ?? z;
    final along = to.containsKey('X') || to.containsKey('Y'), upright = to.containsKey('Z');
    if (!along && !upright && push == null) return;

    if (along || upright) {
      if (mmS > limits.speedMmS + 0.01) no('moves faster than this printer may');
      // After homing, only the printer knows where the nozzle is: first up to a known height, then to a known place.
      if (toZ == null) no('moves before the nozzle is at a known height');
      if (along && (toX == null || toY == null)) no('moves from a place that is not known');
      if (along && upright) no('moves up and along at once');
      if (toZ < 0.02 || toZ > limits.height + _slack) no('moves outside the height of this printer');
      // Lower than what is printed, it would go through it.
      if (toZ < printedTo - _slack) no('goes down into what is already printed');
      if (along && (toX! < -_slack || toX > limits.width + _slack || toY! < -_slack || toY > limits.depth + _slack)) no('moves off the plate');
    }

    final from = (x: x, y: y, z: z);
    final length = !along || from.x == null ? 0.0 : math.sqrt(math.pow(toX! - from.x!, 2) + math.pow(toY! - from.y!, 2));
    if (push != null) _push(push, length: length, along: along, upright: upright, mmS: mmS);
    if (along) {
      clock.move(from.x == null ? 0 : toX! - from.x!, from.y == null ? 0 : toY! - from.y!, mmS);
    } else {
      clock.pause(((upright ? (toZ! - (from.z ?? toZ)).abs() : push!.abs())) / mmS);
    }
    x = toX;
    y = toY;
    z = toZ;
  }

  void _push(double push, {required double length, required bool along, required bool upright, required double mmS}) {
    if (upright) no('pushes filament while it moves up');
    if (push < 0) {
      // Only ever by itself, and hot: a cold end cannot let go of the filament.
      if (along) no('pulls filament back while it moves');
      if (!nozzleReady && used <= 0) no('moves the filament while the nozzle is cold');
      pulledBack -= push;
      if (pulledBack > limits.retractionMm + 2 + _slack) no('pulls the filament back too far');
      if (mmS > limits.retractionSpeedMmS + 0.01) no('pulls the filament back too fast');
      return;
    }
    if (!nozzleReady) no('prints before the nozzle is hot');
    if (!bedReady) no('prints before the plate is warm');
    if (!along) {
      if (push > pulledBack + _slack) no('pushes filament out without moving');
      pulledBack = math.max(0, pulledBack - push);
      if (mmS > limits.retractionSpeedMmS + 0.01) no('pushes the filament too fast');
      return;
    }
    if (mmS > limits.speedMmS + 0.01) no('moves faster than this printer may');
    if (push > 0 && pulledBack > 0.05) no('prints while the filament is pulled back');
    // As much as a line twice as wide as the nozzle and as high as the nozzle is wide, and a little for very short ones.
    final most = (length * 2 * limits.nozzleMm * limits.nozzleMm) / _filamentArea + 0.01;
    if (push > most) no('pushes out far more plastic than a line can take');
    used += push;
    if (push > 0) printedTo = math.max(printedTo, z!);
  }
}

const double _filamentArea = math.pi * 1.75 * 1.75 / 4;
