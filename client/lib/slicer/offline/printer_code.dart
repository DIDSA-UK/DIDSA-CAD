/// The whole file for the printer: our own start and end, and between them the engine's moves, each read and written anew.
///
/// The engine only says where to go and how much to push out. Heat, fan, homing and motors are set here and nowhere else, and a line of the
/// engine's that is not a plain move is an error. `gcode_safety.dart` then reads the finished file as if it came from a stranger.
library;

import 'dart:convert' show LineSplitter;
import 'dart:math' as math;

import '../slicer_api.dart';
import '../slicer_format.dart' show formatNumber;
import 'gcode_safety.dart' show kLastLine, kNoNeedToWaitC;
import 'offline_profiles.dart' show kNotYetPrinted;
import 'offline_settings.dart';

/// Marlin holds the Ender's upright axis to this anyway. Slow enough that the check on speeds means something.
const double _liftSpeed = 5;

/// Warm enough to be nearly ready, too cool to drip while the plate is measured.
const double _waitingC = 150;

typedef FirstLayerHeat = ({double nozzle, double bed});

/// What was printed of one part: the edges of the middles of its lines, supports and rim aside.
class PrintedPart {
  double lowX = double.infinity, lowY = double.infinity, highX = double.negativeInfinity, highY = double.negativeInfinity, top = 0;

  /// The last layer with anything of it, supports too, and whether one before that had nothing.
  int lastLayer = -1;
  bool broken = false;

  void _take(int layer, double x, double y, double z, {required bool ofPart}) {
    if (layer > lastLayer + 1) broken = true;
    lastLayer = layer;
    if (!ofPart) return;
    lowX = math.min(lowX, x);
    lowY = math.min(lowY, y);
    highX = math.max(highX, x);
    highY = math.max(highY, y);
    top = z;
  }
}

/// Where a part stands on the plate, in mm from its corner.
typedef PartBox = ({Place min, Place max});

class PrinterFile {
  const PrinterFile({required this.lines, required this.layers, required this.parts});

  final List<String> lines;
  final int layers;

  /// As many as there were boxes.
  final List<PrintedPart> parts;
}

/// Throws a [SlicerApiException] when the engine wrote anything but moves.
PrinterFile writePrinterFile(Iterable<String> engine, OfflineSettings s, PrinterDetails printer, {required List<PartBox> parts, FirstLayerHeat firstLayer = (nozzle: 0, bed: 0)}) =>
    _Writer(s, printer, firstLayer, parts).write([for (final piece in engine) ...const LineSplitter().convert(piece)]);

final RegExp _layer = RegExp(r'^;; --- layer (\d+) \([\d.]+ @ (\d+(?:\.\d+)?)\) ---$');
final RegExp _feature = RegExp(r'^; feature ([a-z ]{1,30})$');
final RegExp _move = RegExp(r'^G[01]((?: [XYZEF]-?\d+(?:\.\d+)?)+)$');

/// As other slicers name them, for whoever reads the file to draw it. The engine does not say which wall is the outermost.
const Map<String, String> _features = {
  'shells': 'Outer wall',
  'solid fill': 'Internal solid infill',
  'thin fill': 'Gap infill',
  'sparse infill': 'Sparse infill',
  'support': 'Support',
  'brim': 'Brim',
};

class _Writer {
  _Writer(this.s, this.printer, FirstLayerHeat first, this.boxes)
      : nozzle = s.number(SettingName.nozzle),
        bed = s.number(SettingName.bed),
        firstNozzle = (s.number(SettingName.nozzle) + first.nozzle).clamp(150, printer.maxNozzleC).toDouble(),
        firstBed = (s.number(SettingName.bed) + first.bed).clamp(0, printer.maxBedC).toDouble();

  final OfflineSettings s;
  final PrinterDetails printer;
  final double nozzle, bed, firstNozzle, firstBed;
  final List<PartBox> boxes;

  final List<String> out = [];
  double? asked, written; // mm/min: the engine's speed, and what the printer has been told
  double x = 0, y = 0, z = 0, top = 0;
  int layer = -1;
  String feature = '';
  bool pulledBack = false;
  double owed = 0;
  late final List<PrintedPart> printed = [for (final _ in boxes) PrintedPart()];

  /// The parts by the squares of the plate they are on, so that not every point is held against every part.
  static const double _square = 10;
  late final Map<(int, int), List<int>> _at = _spread();

  /// Parts grown by the user's setting reach a little further than their box.
  late final double _over = 0.05 + math.max(0, s.number('outer_size_mm')) / 2;

  Map<(int, int), List<int>> _spread() {
    final out = <(int, int), List<int>>{};
    for (final (i, (:min, :max)) in boxes.indexed) {
      for (var a = ((min.x - _over) / _square).floor(); a <= ((max.x + _over) / _square).floor(); a++) {
        for (var b = ((min.y - _over) / _square).floor(); b <= ((max.y + _over) / _square).floor(); b++) {
          (out[(a, b)] ??= []).add(i);
        }
      }
    }
    return out;
  }

  void _note(double px, double py) {
    if (feature == 'brim') return;
    for (final i in _at[((px / _square).floor(), (py / _square).floor())] ?? const <int>[]) {
      final (:min, :max) = boxes[i];
      if (px < min.x - _over || px > max.x + _over || py < min.y - _over || py > max.y + _over) continue;
      printed[i]._take(layer, px, py, top, ofPart: feature != 'support');
    }
  }

  static Never _odd() => throw SlicerApiException('slicer_failed', message: 'The offline slicer wrote something this app does not know, so the file was not kept.');

  PrinterFile write(List<String> engine) {
    final moves = [for (final line in engine) line.trim()];
    _start(_lineSpot(moves));
    for (final line in moves) {
      if (line.isEmpty || line == 'M83') continue;
      if (_layer.firstMatch(line) case final found?) {
        if (int.parse(found[1]!) != ++layer) _odd();
        _onLayer(double.parse(found[2]!));
      } else if (_feature.firstMatch(line) case final found?) {
        feature = found[1]!;
        if (_features[feature] case final name?) out.add(';TYPE:$name');
      } else if (!line.startsWith(';')) {
        // Before the first layer it only pulls the filament back.
        _go(line.split(';').first.trimRight());
      }
    }
    if (layer < 0) throw SlicerApiException('empty_layer', message: 'There is nothing to print in this.');
    _end();
    return PrinterFile(lines: out, layers: layer + 1, parts: printed);
  }

  void _start(double? lineAt) {
    final slow = formatNumber(s.number('first_layer_acceleration_mm_s2'));
    out.addAll([
      '; Made by the offline slicer of DIDSA CAD, with Kiri:Moto (GridSpace)',
      '; $kNotYetPrinted. Watch the first layers.',
      'G21 ; millimetres',
      'G90 ; places from the corner of the plate',
      'M83 ; filament from where it is',
      'M220 S100 ; speed as in this file',
      'M221 S100 ; flow as in this file',
      'M107',
      'M140 S${_n(firstBed)}',
      'M104 S${_n(math.min(_waitingC, firstNozzle))}',
      'M190 S${_n(firstBed)}',
      'G28 ; home',
      'G29 ; measure the plate',
      'G1 Z10 F${_n(_liftSpeed * 60)}',
      'M109 S${_n(firstNozzle)}',
      'M204 P$slow T$slow',
      'G92 E0',
    ]);
    written = _liftSpeed * 60;
    if (lineAt != null) {
      // One line beside the part, so that the filament flows before it matters.
      final travel = math.min(100.0, printer.maxSpeedMmS!) * 60;
      final from = 10.0, to = math.min(printer.outline[2].x - 10, 70.0), high = s.number('first_layer_height_mm'); // no higher, or the nozzle would come down on it
      final plastic = (to - from) * high * printer.nozzleMm * 2 / _filamentArea;
      out.addAll([
        ';TYPE:Custom',
        'G1 X${_n(from)} Y${_n(lineAt)} F${_n(travel)}',
        'G1 Z${_n(high)} F${_n(_liftSpeed * 60)}',
        'G1 X${_n(to)} E${_n(plastic)} F${_n(math.min(15.0, printer.maxSpeedMmS!) * 60)}',
      ]);
      written = null;
    }
  }

  /// Where along the depth of the plate the first line has room: at the front, or else at the back.
  double? _lineSpot(List<String> moves) {
    const edge = 3.0, room = 4.0;
    final depth = printer.outline[2].y;
    var low = depth, high = 0.0, layers = 0;
    for (final line in moves) {
      if (line.startsWith(';; --- layer') && ++layers > 1) break;
      if (layers == 0 || !line.startsWith('G')) continue;
      final at = RegExp(r' Y(-?\d+(?:\.\d+)?)').firstMatch(line);
      if (at == null) continue;
      final y = double.parse(at[1]!);
      low = math.min(low, y);
      high = math.max(high, y);
    }
    if (low > edge + room) return edge;
    return high < depth - edge - room ? depth - edge : null;
  }

  void _onLayer(double height) {
    if (height <= top) _odd();
    top = height;
    out
      ..add(';LAYER_CHANGE')
      ..add(';Z:${_n(height)}');
    if (layer == 1) {
      if (nozzle != firstNozzle) out.add('${nozzle > firstNozzle + kNoNeedToWaitC ? 'M109' : 'M104'} S${_n(nozzle)}');
      if (bed != firstBed) out.add('${bed > firstBed + kNoNeedToWaitC ? 'M190' : 'M140'} S${_n(bed)}');
      final quick = _n(s.number('acceleration_mm_s2'));
      out.add('M204 P$quick T$quick');
    }
    if (layer == s.number('fan_off_layers').round()) out.add('M106 S${(s.number('fan_percent') * 2.55).round()}');
  }

  void _go(String line) {
    final found = _move.firstMatch(line);
    if (found == null) _odd();
    double? toX, toY, toZ, push;
    for (final word in found[1]!.trim().split(' ')) {
      final value = double.parse(word.substring(1));
      switch (word[0]) {
        case 'X':
          toX = value;
        case 'Y':
          toY = value;
        case 'Z':
          toZ = value;
        case 'E':
          push = value;
        case 'F':
          asked = value;
      }
    }
    if (toZ != null) {
      // Never down into what is printed.
      if (push != null || toZ < top - _sameHeight) _odd();
      z = toZ;
      _write('Z${_n(toZ)}', _liftSpeed * 60);
    }
    if (toX == null && toY == null) {
      if (push == null) return;
      if (push < 0) {
        pulledBack = true;
        owed = 0;
      } else if (pulledBack) {
        pulledBack = false;
      } else {
        // A line too short for the engine's figures to show. Its plastic goes with the next.
        owed += push;
        return;
      }
    } else if (push != null && push > 0) {
      push += owed;
      owed = 0;
    }
    final fromX = x, fromY = y;
    x = toX ?? x;
    y = toY ?? y;
    if (push != null && push > 0 && (toX != null || toY != null)) {
      // Nor above its layer, in the air.
      if ((z - top).abs() > _sameHeight) _odd();
      _note(fromX, fromY);
      _note(x, y);
    }
    final speed = asked ?? _odd();
    // Five figures: a short curve pushes out so little that fewer would be seen in the sum.
    _write([if (toX != null) 'X${_n(toX)}', if (toY != null) 'Y${_n(toY)}', if (push != null) 'E${formatNumber(push, decimals: 5)}'].join(' '), speed);
  }

  void _write(String where, double speed) {
    out.add(speed == written ? 'G1 $where' : 'G1 $where F${_n(speed)}');
    written = speed;
  }

  void _end() {
    out.addAll([';TYPE:Custom', 'M104 S0', 'M140 S0', 'M107', 'G1 E-2 F1800']);
    final up = math.min(top + 10, printer.heightMm);
    if (up - top >= 2) {
      // The plate comes forward, only if the nozzle can clear the part.
      final travel = math.min(100.0, printer.maxSpeedMmS!) * 60;
      out.addAll(['G1 Z${_n(up)} F${_n(_liftSpeed * 60)}', 'G1 X5 Y${_n(printer.outline[2].y - 5)} F${_n(travel)}']);
    }
    out.addAll(['M84 ; motors off', kLastLine]);
  }
}

/// The engine writes a layer's height with fewer figures in one place than in another.
const double _sameHeight = 0.01;

const double _filamentArea = math.pi * kFilamentMm * kFilamentMm / 4;

String _n(double value) => formatNumber(value, decimals: 3);
