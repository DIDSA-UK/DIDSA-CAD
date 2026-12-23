// What a printer file says, for the offline slicer's tests: a plain reader that has nothing to do with the app's own.
import 'dart:io';
import 'dart:math' as math;

const double filamentArea = math.pi * 1.75 * 1.75 / 4;

class PrintedLine {
  PrintedLine(this.type, this.layer, this.z, this.x0, this.y0, this.x1, this.y1, this.push, this.speed);

  final String type;
  final int layer;
  final double z, x0, y0, x1, y1, push, speed;

  double get length => math.sqrt(math.pow(x1 - x0, 2) + math.pow(y1 - y0, 2));
  double get mm3 => push * filamentArea;
}

class PrintedFile {
  PrintedFile(File file) : text = file.readAsLinesSync() {
    double x = 0, y = 0, z = 0, f = 0;
    var type = '';
    for (final line in text) {
      if (line.startsWith(';TYPE:')) type = line.substring(6);
      if (line == ';LAYER_CHANGE') layers++;
      if (!line.startsWith('G1 ')) continue;
      final words = {for (final word in line.substring(3).split(' ')) word[0]: double.parse(word.substring(1))};
      final nx = words['X'] ?? x, ny = words['Y'] ?? y, moves = words.containsKey('X') || words.containsKey('Y');
      z = words['Z'] ?? z;
      f = words['F'] ?? f;
      final push = words['E'] ?? 0;
      if (layers >= 0 && moves && type != 'Custom') {
        if (push > 0) {
          printed.add(PrintedLine(type, layers, z, x, y, nx, ny, push, f / 60));
        } else {
          travels.add(PrintedLine(type, layers, z, x, y, nx, ny, 0, f / 60));
        }
      } else if (layers >= 0 && push < 0) {
        pulls.add((layer: layers, mm: -push, speed: f / 60));
      }
      x = nx;
      y = ny;
    }
    layers++;
  }

  final List<String> text;

  /// Counted from 0 while reading, so -1 before the first.
  int layers = -1;
  final List<PrintedLine> printed = [];
  final List<PrintedLine> travels = [];
  final List<({int layer, double mm, double speed})> pulls = [];

  Iterable<PrintedLine> on(int layer) => printed.where((l) => l.layer == layer);
  Iterable<PrintedLine> of(String type) => printed.where((l) => l.type == type);
  double mm3(Iterable<PrintedLine> lines) => lines.fold(0, (sum, l) => sum + l.mm3);

  ({double left, double front, double right, double back}) edges(Iterable<PrintedLine> lines) {
    var left = double.infinity, front = double.infinity, right = double.negativeInfinity, back = double.negativeInfinity;
    for (final l in lines) {
      left = math.min(left, math.min(l.x0, l.x1));
      right = math.max(right, math.max(l.x0, l.x1));
      front = math.min(front, math.min(l.y0, l.y1));
      back = math.max(back, math.max(l.y0, l.y1));
    }
    return (left: left, front: front, right: right, back: back);
  }
}
