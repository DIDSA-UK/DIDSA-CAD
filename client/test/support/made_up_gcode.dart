// Print files made up for the layer preview's tests, in the words OrcaSlicer uses. Nothing here is a real slicer's output.
import 'dart:math' as math;

/// A print shaped like the test bracket as far as these tests care: 60 x 40 x 40 mm in the middle of a 200 mm plate, 200 layers of 0.2 mm,
/// with a support beside it from the second layer to the half way one. Relative E.
String madeUpBracket({int layers = 200, double layer = 0.2, bool support = true}) {
  final out = StringBuffer()
    ..writeln('; made up')
    ..writeln('M83')
    ..writeln(';TYPE:Custom')
    ..writeln(';DIDSA_START')
    ..writeln('G28')
    ..writeln('G1 X10 Y20 Z0.28 F5000')
    ..writeln('G1 X10 Y145 E15')
    ..writeln(';DIDSA_BODY');
  String n(double v) => v.toStringAsFixed(3);
  void loop(double x0, double y0, double x1, double y1) {
    out.writeln('G1 X${n(x0)} Y${n(y0)} F9000');
    for (final (x, y) in [(x1, y0), (x1, y1), (x0, y1), (x0, y0)]) {
      out.writeln('G1 X${n(x)} Y${n(y)} E.5');
    }
  }

  for (var i = 1; i <= layers; i++) {
    final z = i * layer;
    out
      ..writeln(';LAYER_CHANGE')
      ..writeln(';Z:${n(z)}')
      ..writeln(';HEIGHT:$layer')
      ..writeln('G1 E-1 F1800')
      ..writeln('G1 Z${n(z + 0.4)} F9000') // a hop
      ..writeln('G1 X80 Y90')
      ..writeln('G1 Z${n(z)}')
      ..writeln('G1 E1 F1800')
      ..writeln(';TYPE:Outer wall');
    loop(70.2, 80.2, 129.8, 119.8);
    out.writeln(';TYPE:Inner wall');
    loop(70.6, 80.6, 129.4, 119.4);
    out.writeln(';TYPE:Sparse infill');
    out.writeln('G1 X72 Y82');
    out.writeln('G1 X128 Y118 E2');
    if (support && i > 1 && i <= layers ~/ 2) {
      out.writeln(';TYPE:Support');
      loop(135, 90, 145, 110);
    }
  }
  out
    ..writeln(';TYPE:Custom')
    ..writeln(';DIDSA_END')
    ..writeln('G91')
    ..writeln('G1 Z10')
    ..writeln('G90')
    ..writeln('G1 X0 Y0')
    ..writeln('M104 S0');
  return out.toString();
}

/// A circle of [corners] sides as one run, [layers] times over, for thinning.
String madeUpRings({required int layers, required int corners, double radius = 40}) {
  final out = StringBuffer('M83\nG28\n');
  for (var i = 1; i <= layers; i++) {
    out.writeln(';LAYER_CHANGE\n;Z:${(i * 0.2).toStringAsFixed(2)}\n;TYPE:Outer wall\nG1 Z${(i * 0.2).toStringAsFixed(2)}\nG1 X${100 + radius} Y100');
    for (var k = 1; k <= corners; k++) {
      final a = 2 * math.pi * k / corners;
      out.writeln('G1 X${(100 + radius * math.cos(a)).toStringAsFixed(3)} Y${(100 + radius * math.sin(a)).toStringAsFixed(3)} E.1');
    }
    out.writeln(';TYPE:Sparse infill');
    for (var k = 0; k < 20; k++) {
      out.writeln('G1 X70 Y${80 + 2 * k}\nG1 X130 Y${81 + 2 * k} E1');
    }
  }
  return out.toString();
}
