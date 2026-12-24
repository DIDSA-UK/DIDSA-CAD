/// Looking through the layers of a finished print: which layer is shown, and drawing it on the plate. The file is read by
/// `gcode_layers.dart`; the buttons and the legend are in `layer_controls.dart`.
library;

import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../viewport3d/orbit_camera.dart';
import 'gcode_layers.dart';

/// Each kind's colour, on the plate's dark background. Supports are the only green, to be told from the walls at a glance.
const Map<LineKind, Color> kLineColors = {
  LineKind.outerWall: Color(0xFFFF8A3C),
  LineKind.innerWall: Color(0xFFF5D547),
  LineKind.overhang: Color(0xFF5B8DEF),
  LineKind.infill: Color(0xFFD9534F),
  LineKind.solid: Color(0xFFB07CE8),
  LineKind.support: Color(0xFF3CC77A),
  LineKind.skirt: Color(0xFF2BC4D8),
  LineKind.other: Color(0xFF9AA4AE),
  LineKind.travel: Color(0x80FFFFFF),
};

/// What the layers below the one shown are drawn of: enough to give the print its shape.
const Set<LineKind> _shapeKinds = {LineKind.outerWall, LineKind.overhang, LineKind.support};

/// The most lines drawn at a time, about: of the layers below together, and of the one shown. And the most layers below.
const int kMostLinesBelow = 40000;
const int kMostLinesShown = 80000;
const int kMostLayersBelow = 100;

/// One visit to the layer preview. Its [data] is null while the file is on its way, or when it could not be read ([problem]).
class LayerView extends ChangeNotifier {
  LayerView(this.job, {this.wallsAlike = false});

  /// The slicing job whose file is looked at.
  final String job;

  /// The file calls every wall an outer one, so the legend must not say that they are.
  final bool wallsAlike;

  GcodeLayers? get data => _data;
  GcodeLayers? _data;
  String? get problem => _problem;
  String? _problem;

  /// The layer shown, from 0: all of it, on the shape of those below.
  int get layer => _layer;
  int _layer = 0;

  bool get travel => _travel;
  bool _travel = false;

  /// How many lines of the shape kinds each layer has, for choosing how many layers below can be drawn.
  Int32List _shapeLines = Int32List(0);
  Set<LineKind> _below = _shapeKinds;

  /// The kinds the file has, in the legend's order, without travel.
  List<LineKind> kinds = const [];

  void ready(GcodeLayers data) {
    if (data.layers == 0) return fail('No layers were found in this file.');
    _data = data;
    _layer = data.layers - 1;
    final has = data.kinds;
    kinds = [for (final kind in LineKind.values) if (kind != LineKind.travel && has.contains(kind)) kind];
    // A file that does not say what its lines are is drawn whole.
    _below = has.any(_shapeKinds.contains) ? _shapeKinds : {LineKind.other};
    _shapeLines = Int32List(data.layers);
    for (var i = 0; i < data.layers; i++) {
      for (var r = data.firstRun[i]; r < data.firstRun[i + 1]; r++) {
        if (_below.contains(LineKind.values[data.runKind[r]])) _shapeLines[i] += data.runStart[r + 1] - data.runStart[r] - 1;
      }
    }
    notifyListeners();
  }

  void fail(String why) {
    _problem = why;
    notifyListeners();
  }

  void show(int layer) {
    final data = _data;
    if (data == null) return;
    final to = layer.clamp(0, data.layers - 1);
    if (to == _layer) return;
    _layer = to;
    notifyListeners();
  }

  void step(int by) => show(_layer + by);

  void showTravel(bool on) {
    if (on == _travel) return;
    _travel = on;
    notifyListeners();
  }

  /// The layers to draw under the one shown, lowest first, and how many there are between one and the next ([every]). When they have too
  /// many lines, their points are thinned until those left are [apart] pixels from each other: corners stay where they are, which
  /// leaving out whole layers or every so many points would not do.
  ({List<int> layers, int every, double apart}) under({int most = kMostLinesBelow}) {
    final every = math.max(1, (_layer / kMostLayersBelow).ceil());
    // By their own numbers, so that the same ones stay while the slider moves. And always the one just below.
    final layers = [for (var i = 0; i < _layer; i += every) i, if (_layer > 0 && (_layer - 1) % every != 0) _layer - 1];
    var total = 0;
    for (final i in layers) {
      total += _shapeLines[i];
    }
    return (layers: layers, every: every, apart: total <= most ? 0 : math.min(8, 1.5 * total / most));
  }
}

/// How a layer with more lines to draw than [most] is thinned: one run in [others] of the rest is drawn, and the outer walls, which give
/// the shape, all of them unless they are too many by themselves ([outer]). Their points are also thinned on the screen to be [apart]
/// pixels from each other, which is all that helps with one very long line. Only what is [shown] counts.
({int outer, int others, double apart}) thinningOf(GcodeLayers data, int layer, Set<LineKind> shown, {int most = kMostLinesShown}) {
  var outer = 0, others = 0;
  for (var r = data.firstRun[layer]; r < data.firstRun[layer + 1]; r++) {
    final kind = LineKind.values[data.runKind[r]], lines = data.runStart[r + 1] - data.runStart[r] - 1;
    if (kind == LineKind.outerWall) {
      outer += lines;
    } else if (shown.contains(kind)) {
      others += lines;
    }
  }
  if (!shown.contains(LineKind.outerWall)) outer = 0;
  // What the walls leave, but never less than a quarter: the inside is not lost altogether.
  final left = math.max(most - outer, math.max(1, most ~/ 4));
  final total = outer + others;
  return (outer: math.max(1, (outer / most).ceil()), others: math.max(1, (others / left).ceil()), apart: total <= most ? 0 : math.min(8, 1.5 * total / most));
}

/// Draws a [LayerView] on the plate. Kept by the view that paints, for its buffers.
class LayerPainting {
  final Map<LineKind, _Lines> _lines = {for (final kind in LineKind.values) kind: _Lines()};

  /// [right] is the camera's own right, on the plate.
  void paint(Canvas canvas, Size size, OrbitCamera camera, vm.Vector3 right, vm.Vector3 centre, LayerView view) {
    final data = view.data;
    if (data == null || size.isEmpty) return;
    final to = _Projection(camera.cameraFor(size).getViewTransform(size).storage, size);
    // How many pixels a millimetre is at the middle of the plate, for lines as wide as the printer lays them.
    final a = to.of(centre), b = to.of(centre + right * 10);
    final perMm = a == null || b == null ? 1.0 : (b - a).distance / 10;
    double wide(double mm) => (mm * perMm).clamp(1.0, 24.0);

    final (layers: below, :every, :apart) = view.under();
    if (below.isNotEmpty) {
      for (final lines in _lines.values) {
        lines.clear();
      }
      for (final i in below) {
        _gather(data, i, to, view._below, (outer: 1, others: 1, apart: apart));
      }
      // Thick enough to close the gap between one drawn layer and the next.
      final gap = data.z[view.layer] / (view.layer + 1) * every;
      for (final kind in view._below) {
        _lines[kind]!.draw(canvas, _stroke(Color.lerp(kLineColors[kind], const Color(0xFF1B2128), 0.55)!, wide(math.max(0.45, gap))));
      }
    }

    for (final lines in _lines.values) {
      lines.clear();
    }
    final shown = {...view.kinds, if (view.travel) LineKind.travel};
    _gather(data, view.layer, to, shown, thinningOf(data, view.layer, shown));
    // Travel underneath, and the outer walls, which give the shape, on top.
    for (final kind in [LineKind.travel, ...LineKind.values.reversed.where((k) => k != LineKind.travel)]) {
      if (!shown.contains(kind)) continue;
      _lines[kind]!.draw(canvas, _stroke(kLineColors[kind]!, kind == LineKind.travel ? 1 : wide(0.36)));
    }
  }

  static Paint _stroke(Color color, double width) => Paint()
    ..color = color
    ..strokeCap = StrokeCap.round
    ..strokeWidth = width;

  /// Adds one layer's lines, thinned as [thin] says. A run keeps its last point.
  void _gather(GcodeLayers data, int layer, _Projection to, Set<LineKind> kinds, ({int outer, int others, double apart}) thin) {
    final near = thin.apart * thin.apart;

    final m = to.m, z = data.z[layer];
    // The part of the sum that is the same for the whole layer.
    final x0 = m[8] * z + m[12], y0 = m[9] * z + m[13], w0 = m[11] * z + m[15];
    final halfWidth = to.size.width / 2, halfHeight = to.size.height / 2;
    final points = data.points;
    var walls = 0, rest = 0;
    for (var r = data.firstRun[layer]; r < data.firstRun[layer + 1]; r++) {
      final kind = LineKind.values[data.runKind[r]];
      if (!kinds.contains(kind)) continue;
      if (kind == LineKind.outerWall ? walls++ % thin.outer != 0 : rest++ % thin.others != 0) continue;
      final start = data.runStart[r], end = data.runStart[r + 1];
      final lines = _lines[kind]!..room(4 * (end - start));
      final out = lines.buffer;
      var n = lines.length;
      var lastX = 0.0, lastY = 0.0;
      var has = false;
      for (var p = start; p < end; p++) {
        final x = points[2 * p] * kPointStepMm, y = points[2 * p + 1] * kPointStepMm;
        final w = m[3] * x + m[7] * y + w0;
        // Behind the camera, which only happens when zoomed far in: that line is left out.
        if (w < 1e-3) {
          has = false;
          continue;
        }
        final sx = ((m[0] * x + m[4] * y + x0) / w + 1) * halfWidth, sy = (1 - (m[1] * x + m[5] * y + y0) / w) * halfHeight;
        if (has && p < end - 1 && (sx - lastX) * (sx - lastX) + (sy - lastY) * (sy - lastY) < near) continue;
        if (has) {
          out[n++] = lastX;
          out[n++] = lastY;
          out[n++] = sx;
          out[n++] = sy;
        }
        lastX = sx;
        lastY = sy;
        has = true;
      }
      lines.length = n;
    }
  }
}

class _Projection {
  const _Projection(this.m, this.size);

  /// Column by column.
  final Float32List m;
  final Size size;

  Offset? of(vm.Vector3 p) {
    final w = m[3] * p.x + m[7] * p.y + m[11] * p.z + m[15];
    if (w < 1e-3) return null;
    return Offset(((m[0] * p.x + m[4] * p.y + m[8] * p.z + m[12]) / w + 1) * size.width / 2, (1 - (m[1] * p.x + m[5] * p.y + m[9] * p.z + m[13]) / w) * size.height / 2);
  }
}

/// Ends of lines on the screen, two numbers for each end.
class _Lines {
  Float32List buffer = Float32List(256);
  int length = 0;

  void clear() => length = 0;

  void room(int more) {
    if (length + more <= buffer.length) return;
    buffer = Float32List(math.max(buffer.length * 2, length + more))..setRange(0, length, buffer);
  }

  void draw(Canvas canvas, Paint paint) {
    // A copy: the drawing is carried out later, and the buffer is used again at once.
    if (length > 0) canvas.drawRawPoints(PointMode.lines, buffer.sublist(0, length), paint);
  }
}
