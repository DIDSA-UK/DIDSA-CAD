/// The parts of an offline slice as one mesh, looked over before the engine gets it. No plugin, no screen: it runs in its own isolate.
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../slicer_api.dart';
import '../slicer_format.dart' show formatNumber;
import '../setting_table.dart' show aboutSetting;
import 'offline_settings.dart' show Place;

/// More than this a phone's web view may not have the memory for.
const int kMostOfflineTriangles = 1000000;

/// A part to print: binary STL in millimetres, and where it stands, as [SliceItem.matrix].
typedef OfflinePart = ({File stl, List<double> matrix});

class OfflineModel {
  const OfflineModel({required this.vertices, required this.min, required this.max, required this.parts, required this.hangs, required this.standsOnMm2});

  /// Nine numbers a triangle, mm, the middle of the plate at 0,0.
  final Float32List vertices;

  /// On the plate, from its corner.
  final Place min, max;

  /// Each part's own edges, and where its numbers end in [vertices].
  final List<({Place min, Place max, int end})> parts;

  /// Whether some of it hangs over nothing, flatter than the profile's own angle for supports.
  final bool hangs;

  /// How much of it touches the plate.
  final double standsOnMm2;
}

/// How far a part may be from the plate and still stand on it.
const double _touching = 0.05;

/// An area smaller than this that looks down is a chamfer or the top of a small hole, and prints without help.
const double _hangingMm2 = 40;

/// Room for rounding, as on the server.
const double _edge = 0.01;

/// [grows]: how much further out than the model the print will go on every side.
///
/// Reads the parts and puts them where they stand. Throws a [SlicerApiException] that names the part for one that cannot be printed.
OfflineModel readParts(List<OfflinePart> parts, PrinterDetails printer, {double supportBelowDeg = 40, double grows = 0}) {
  if (parts.isEmpty) throw SlicerApiException('bad_request', message: 'There is nothing on the plate.');
  final files = <Uint8List>[];
  var triangles = 0;
  for (final (i, part) in parts.indexed) {
    final bytes = _read(part.stl, i);
    triangles += (bytes.length - 84) ~/ 50;
    if (triangles > kMostOfflineTriangles) {
      throw SlicerApiException('too_large', message: 'This is too detailed for the offline slicer, which takes up to ${formatNumber(kMostOfflineTriangles / 1e6)} million triangles. Slice it with a server.', field: 'items[$i]');
    }
    files.add(bytes);
  }

  final width = printer.outline[2].x, depth = printer.outline[2].y;
  final out = Float32List(triangles * 9), places = <({Place min, Place max, int end})>[];
  final flat = math.cos(supportBelowDeg * math.pi / 180);
  var at = 0, hanging = 0.0, standing = 0.0;
  var minX = double.infinity, minY = double.infinity, minZ = double.infinity;
  var maxX = double.negativeInfinity, maxY = double.negativeInfinity, maxZ = double.negativeInfinity;
  for (final (i, part) in parts.indexed) {
    final m = part.matrix;
    if (m.length != 12 || m.any((n) => !n.isFinite)) throw SlicerApiException('bad_request', field: 'items[$i]');
    final data = ByteData.sublistView(files[i]), count = (files[i].length - 84) ~/ 50;
    final begin = at;
    var lowX = double.infinity, lowY = double.infinity, lowZ = double.infinity;
    var highX = double.negativeInfinity, highY = double.negativeInfinity, highZ = double.negativeInfinity;
    for (var t = 0; t < count; t++) {
      for (var c = 0; c < 3; c++) {
        final o = 84 + t * 50 + 12 + c * 12;
        final x = data.getFloat32(o, Endian.little), y = data.getFloat32(o + 4, Endian.little), z = data.getFloat32(o + 8, Endian.little);
        final px = m[0] * x + m[1] * y + m[2] * z + m[3], py = m[4] * x + m[5] * y + m[6] * z + m[7], pz = m[8] * x + m[9] * y + m[10] * z + m[11];
        if (!px.isFinite || !py.isFinite || !pz.isFinite) throw SlicerApiException('bad_model', message: 'This model is damaged: some of its points are nowhere.', field: 'items[$i]');
        lowX = math.min(lowX, px);
        lowY = math.min(lowY, py);
        lowZ = math.min(lowZ, pz);
        highX = math.max(highX, px);
        highY = math.max(highY, py);
        highZ = math.max(highZ, pz);
        out[at++] = px - width / 2;
        out[at++] = py - depth / 2;
        out[at++] = pz;
      }
    }
    bool off(double more) => lowX - more < -_edge || lowY - more < -_edge || highX + more > width + _edge || highY + more > depth + _edge;
    if (off(0)) throw SlicerApiException('off_plate', field: 'items[$i]');
    if (off(grows)) {
      throw SlicerApiException('off_plate', message: 'With "${aboutSetting('outer_size_mm')?.label}" set, the part goes over the edge of the plate. Move it, or make that smaller.', field: 'outer_size_mm');
    }
    if (lowZ.abs() > _touching) throw SlicerApiException('off_plate', message: 'The part does not stand on the plate.', field: 'items[$i]');
    if (highZ > printer.heightMm + _edge) throw SlicerApiException('too_tall', field: 'items[$i]');
    if (highZ - lowZ < 0.01) throw SlicerApiException('bad_model', message: 'This model is flat, so there is nothing to print.', field: 'items[$i]');
    final mesh = Float32List.sublistView(out, begin, at);
    if (!isClosed(mesh)) throw SlicerApiException('mesh_open', field: 'items[$i]');
    // A mirror image, or a model drawn inside out, would come out as a hole.
    if (_volume(mesh) < 0) _turnInsideOut(mesh);
    for (var o = 0; o < mesh.length; o += 9) {
      final (nx, ny, nz) = _normal(mesh, o);
      final double area = math.sqrt(nx * nx + ny * ny + nz * nz) / 2;
      if (area == 0 || nz >= 0) continue;
      final high = math.max(mesh[o + 2], math.max(mesh[o + 5], mesh[o + 8]));
      if (high < lowZ + 0.1) {
        standing += -nz / 2;
      } else if (high > lowZ + 0.3 && -nz / 2 > flat * area) {
        hanging += area;
      }
    }
    places.add((min: (x: lowX, y: lowY, z: lowZ), max: (x: highX, y: highY, z: highZ), end: at));
    minX = math.min(minX, lowX);
    minY = math.min(minY, lowY);
    minZ = math.min(minZ, lowZ);
    maxX = math.max(maxX, highX);
    maxY = math.max(maxY, highY);
    maxZ = math.max(maxZ, highZ);
  }
  return OfflineModel(
    vertices: out,
    min: (x: minX, y: minY, z: minZ),
    max: (x: maxX, y: maxY, z: maxZ),
    parts: places,
    hangs: hanging > _hangingMm2,
    standsOnMm2: standing,
  );
}

Uint8List _read(File stl, int i) {
  final Uint8List bytes;
  try {
    // The size first: a file that is far too large is not read at all.
    if (stl.lengthSync() > 84 + 50 * kMostOfflineTriangles) return Uint8List(84 + 50 * (kMostOfflineTriangles + 1));
    bytes = stl.readAsBytesSync();
  } on FileSystemException {
    throw SlicerApiException('bad_model', message: 'The model could not be read from this device.', field: 'items[$i]');
  }
  final count = bytes.length < 84 ? 0 : ByteData.sublistView(bytes).getUint32(80, Endian.little);
  if (count == 0 || bytes.length != 84 + 50 * count) throw SlicerApiException('bad_model', message: 'This model is damaged, or has nothing in it.', field: 'items[$i]');
  return bytes;
}

(double, double, double) _normal(Float32List v, int o) {
  final ax = v[o + 3] - v[o], ay = v[o + 4] - v[o + 1], az = v[o + 5] - v[o + 2];
  final bx = v[o + 6] - v[o], by = v[o + 7] - v[o + 1], bz = v[o + 8] - v[o + 2];
  return (ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx);
}

double _volume(Float32List v) {
  var six = 0.0;
  for (var o = 0; o < v.length; o += 9) {
    final (nx, ny, nz) = _normal(v, o);
    six += nx * v[o] + ny * v[o + 1] + nz * v[o + 2];
  }
  return six;
}

void _turnInsideOut(Float32List v) {
  for (var o = 0; o < v.length; o += 9) {
    for (var i = 0; i < 3; i++) {
      final keep = v[o + 3 + i];
      v[o + 3 + i] = v[o + 6 + i];
      v[o + 6 + i] = keep;
    }
  }
}

/// Whether every edge has a triangle on both sides, going opposite ways. Corners within a thousandth of a millimetre are the same one.
bool isClosed(Float32List v) {
  final corners = <(int, int, int), int>{};
  final ids = Int32List(v.length ~/ 3);
  for (var i = 0; i < ids.length; i++) {
    ids[i] = corners.putIfAbsent(((v[i * 3] * 1000).round(), (v[i * 3 + 1] * 1000).round(), (v[i * 3 + 2] * 1000).round()), () => corners.length);
  }
  final many = corners.length, edges = <int, int>{};
  for (var t = 0; t < ids.length; t += 3) {
    final a = ids[t], b = ids[t + 1], c = ids[t + 2];
    if (a == b || b == c || c == a) continue; // No area, and no edges of its own.
    for (final (from, to) in [(a, b), (b, c), (c, a)]) {
      final key = from < to ? from * many + to : to * many + from, way = from < to ? 1 : -1;
      final sum = (edges[key] ?? 0) + way;
      if (sum == 0) {
        edges.remove(key);
      } else {
        edges[key] = sum;
      }
    }
  }
  return edges.isEmpty;
}

/// How thick the part is, about, where a plane cuts it: twice the area over the length of the edges. For a wall that is its thickness, for a
/// disc its radius. The plane is at [at] along axis [axis] of [v]; 0 when there is nothing there.
double thicknessAt(Float32List v, int axis, double at) {
  final a = (axis + 1) % 3, b = (axis + 2) % 3;
  var twice = 0.0, round = 0.0;
  for (var o = 0; o < v.length; o += 9) {
    // Where the outline goes in, and where it comes out: always the same way round, so the area adds up.
    double? inA, inB, outA, outB;
    for (var c = 0; c < 3; c++) {
      final p = o + c * 3, q = o + (c + 1) % 3 * 3;
      final under = v[p + axis] < at;
      if (under == v[q + axis] < at) continue;
      final part = (at - v[p + axis]) / (v[q + axis] - v[p + axis]);
      final ca = v[p + a] + part * (v[q + a] - v[p + a]), cb = v[p + b] + part * (v[q + b] - v[p + b]);
      if (under) {
        (inA, inB) = (ca, cb);
      } else {
        (outA, outB) = (ca, cb);
      }
    }
    if (inA == null || outA == null) continue;
    twice += inA * outB! - outA * inB!;
    round += math.sqrt(math.pow(outA - inA, 2) + math.pow(outB - inB, 2));
  }
  return round == 0 ? 0 : twice.abs() / round;
}

/// Which parts cover each spot of the plate, seen from above, with all that hangs over. Parts that stand in each other's hollows are still
/// told apart, which their boxes would not do.
class Ground {
  Ground(OfflineModel model, this.width, this.depth)
      : _cell = math.max(0.2, math.max(width, depth) / 2000),
        _parts = model.parts {
    _across = (width / _cell).ceil() + 1;
    _down = (depth / _cell).ceil() + 1;
    _one = Uint16List(_across * _down);
    var o = 0;
    for (final (i, part) in _parts.indexed) {
      for (; o < part.end; o += 9) {
        _cover(model.vertices, o, i);
      }
    }
  }

  final double width, depth, _cell;
  final List<({Place min, Place max, int end})> _parts;
  late final int _across, _down;

  /// The part's number and one, or [_several].
  late final Uint16List _one;
  static const int _several = 0xffff;
  final Map<int, List<int>> _shared = {};

  void _cover(Float32List v, int o, int part) {
    final xs = [for (var c = 0; c < 3; c++) (v[o + c * 3] + width / 2) / _cell], ys = [for (var c = 0; c < 3; c++) (v[o + c * 3 + 1] + depth / 2) / _cell];
    final first = ys.reduce(math.min).floor().clamp(0, _down - 1), last = ys.reduce(math.max).floor().clamp(0, _down - 1);
    for (var row = first; row <= last; row++) {
      // How far the triangle reaches to both sides within this row.
      var low = double.infinity, high = double.negativeInfinity;
      void take(double x) {
        low = math.min(low, x);
        high = math.max(high, x);
      }

      for (var c = 0; c < 3; c++) {
        final d = (c + 1) % 3;
        if (ys[c] >= row && ys[c] <= row + 1) take(xs[c]);
        for (final edge in [row, row + 1]) {
          if ((ys[c] < edge) != (ys[d] < edge)) take(xs[c] + (edge - ys[c]) / (ys[d] - ys[c]) * (xs[d] - xs[c]));
        }
      }
      if (low > high) continue;
      for (var column = low.floor().clamp(0, _across - 1); column <= high.floor().clamp(0, _across - 1); column++) {
        _mark(row * _across + column, part);
      }
    }
  }

  void _mark(int cell, int part) {
    final had = _one[cell];
    if (had == part + 1) return;
    if (had == 0) {
      _one[cell] = part + 1;
    } else if (had != _several) {
      _one[cell] = _several;
      _shared[cell] = [had - 1, part];
    } else if (!_shared[cell]!.contains(part)) {
      _shared[cell]!.add(part);
    }
  }

  /// The parts that cover the spot at [x], [y], in mm from the corner of the plate.
  List<int> at(double x, double y) {
    final column = (x / _cell).floor(), row = (y / _cell).floor();
    if (column < 0 || row < 0 || column >= _across || row >= _down) return const [];
    final cell = row * _across + column;
    return switch (_one[cell]) { 0 => const [], _several => _shared[cell]!, final one => [one - 1] };
  }

  Place min(int part) => _parts[part].min;
  Place max(int part) => _parts[part].max;
  int get parts => _parts.length;
}
