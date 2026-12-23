/// Opening a model file for printing: the full mesh in millimetres with z up, a copy of it on the disk to send, and one to draw.
///
/// The slicer always gets every triangle. Only the drawn copy may be thinned, as in the mesh viewer.
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, visibleForTesting;
import 'package:vector_math/vector_math.dart' as vm;

import '../mesh_viewer/mesh_data.dart';
import 'slicer_api.dart' show PlatePoint;
import 'slicer_format.dart' show formatNumber;

const Set<String> kSlicerFileTypes = {'stl', 'obj', 'ply', 'gltf', 'glb'};

/// The most the server takes (200 MB of STL). Checked here too, so nobody waits for a transfer that will be refused.
const int kMaxSliceTriangles = (200 * 1024 * 1024 - 84) ~/ 50;

/// The unit a file's numbers are in.
enum ModelUnit {
  millimetres('Millimetres', 1),
  inches('Inches', 25.4),
  metres('Metres', 1000);

  const ModelUnit(this.label, this.mm);

  final String label;
  final double mm;
}

/// glTF says it is in metres; the other formats do not say, and are nearly always in millimetres.
ModelUnit usualUnit(String extension) => extension == 'gltf' || extension == 'glb' ? ModelUnit.metres : ModelUnit.millimetres;

/// Whether a part this size probably had its unit guessed wrong: under 1 mm, or over a metre.
bool sizeLooksWrong(vm.Vector3 sizeMm) {
  final longest = math.max(sizeMm.x, math.max(sizeMm.y, sizeMm.z));
  return longest < 1 || longest > 1000;
}

/// "60 x 40 x 40 mm"
String formatSize(vm.Vector3 size) => '${[size.x, size.y, size.z].map((v) => formatNumber(v, decimals: v < 10 ? 2 : 1)).join(' × ')} mm';

class LoadedModel {
  const LoadedModel({required this.name, required this.stl, required this.mesh, required this.min, required this.max, required this.unit});

  /// The file's name, as the user knows it.
  final String name;

  /// Every triangle, binary STL, in millimetres and z up: what the server gets.
  final File stl;

  /// The same shape to draw, thinned if it is very large.
  final DecodedMesh mesh;
  final vm.Vector3 min;
  final vm.Vector3 max;
  final ModelUnit unit;

  vm.Vector3 get size => max - min;
}

/// A model on the plate. [matrix] takes it from its own millimetres to the plate's.
class PlatePart {
  PlatePart({required this.id, required this.model, required this.matrix});

  /// Ours, for telling parts apart. Never sent.
  final int id;
  final LoadedModel model;
  vm.Matrix4 matrix;

  /// The server's name for the model once it has been sent.
  String? modelId;

  String get name => model.name;

  /// [matrix] as the API wants it: the first three rows, row by row.
  List<double> get rows => [
        for (var row = 0; row < 3; row++)
          for (var column = 0; column < 4; column++) matrix.entry(row, column),
      ];

  /// How high the part reaches above the plate where it stands now. Exact for an upright part, never too low for a tipped one.
  double get topMm {
    var top = double.negativeInfinity;
    for (var i = 0; i < 8; i++) {
      final corner = vm.Vector3(i & 1 == 0 ? model.min.x : model.max.x, i & 2 == 0 ? model.min.y : model.max.y, i & 4 == 0 ? model.min.z : model.max.z);
      top = math.max(top, matrix.transformed3(corner).z);
    }
    return top;
  }
}

/// Stands a model with these bounds upright on the plate, its middle over [centre].
vm.Matrix4 standingAt(vm.Vector3 min, vm.Vector3 max, PlatePoint centre) =>
    vm.Matrix4.translationValues(centre.x - (min.x + max.x) / 2, centre.y - (min.y + max.y) / 2, -min.z);

class _LoadRequest {
  const _LoadRequest(this.path, this.extension, this.unit, this.stlPath, this.maxDrawn);

  final String path;
  final String extension;
  final ModelUnit unit;
  final String stlPath;
  final int maxDrawn;
}

/// Reads the model at [path] and writes its STL into [folder]. Off the main isolate: a large file takes seconds.
Future<LoadedModel> loadModel({
  required String path,
  required String name,
  required String extension,
  required ModelUnit unit,
  required Directory folder,
  required int maxDrawnTriangles,
}) async {
  final request = _LoadRequest(path, extension, unit, _newStl(folder), maxDrawnTriangles);
  return _loaded(request, name, await compute(_load, request));
}

/// [loadModel] on this isolate, for tests.
@visibleForTesting
LoadedModel loadModelHere({
  required String path,
  required String name,
  required String extension,
  required ModelUnit unit,
  required Directory folder,
  required int maxDrawnTriangles,
}) {
  final request = _LoadRequest(path, extension, unit, _newStl(folder), maxDrawnTriangles);
  return _loaded(request, name, _load(request));
}

int _written = 0;

String _newStl(Directory folder) => '${folder.path}${Platform.pathSeparator}part-${_written++}.stl';

LoadedModel _loaded(_LoadRequest request, String name, (DecodedMesh, List<double>, List<double>) read) {
  final (mesh, min, max) = read;
  return LoadedModel(
    name: name,
    stl: File(request.stlPath),
    mesh: mesh,
    min: vm.Vector3(min[0], min[1], min[2]),
    max: vm.Vector3(max[0], max[1], max[2]),
    unit: request.unit,
  );
}

(DecodedMesh, List<double>, List<double>) _load(_LoadRequest request) {
  final bytes = File(request.path).readAsBytesSync();
  final decoded = switch (request.extension) {
    'stl' => decodeStl(bytes),
    'ply' => decodePly(bytes),
    'obj' => decodeObj(String.fromCharCodes(bytes)),
    'gltf' || 'glb' => decodeGltf(bytes),
    final other => throw MeshImportError('The slicer cannot open ".$other" files.'),
  };
  if (decoded.triangleCount == 0) throw MeshImportError('There is no shape in this file.');
  if (decoded.triangleCount > kMaxSliceTriangles) {
    throw MeshImportError('It has ${(decoded.triangleCount / 1e6).toStringAsFixed(1)} million triangles. The slicer takes up to ${(kMaxSliceTriangles / 1e6).toStringAsFixed(1)} million.');
  }
  final mesh = toPrintSpace(decoded, unit: request.unit, yUp: request.extension == 'gltf' || request.extension == 'glb');
  final (min, max) = _bounds(mesh.positions);
  File(request.stlPath).writeAsBytesSync(encodeSliceStl(mesh.positions));
  return (decimateToTriangleBudget(mesh, request.maxDrawn), min, max);
}

/// [mesh] in millimetres with z up, without its textures.
DecodedMesh toPrintSpace(DecodedMesh mesh, {required ModelUnit unit, required bool yUp}) {
  Float32List convert(Float32List from, double scale) {
    final out = Float32List(from.length);
    for (var i = 0; i + 2 < from.length; i += 3) {
      out[i] = from[i] * scale;
      // A quarter turn about x, not a swap of two axes, which would mirror the part.
      out[i + 1] = (yUp ? -from[i + 2] : from[i + 1]) * scale;
      out[i + 2] = (yUp ? from[i + 1] : from[i + 2]) * scale;
    }
    return out;
  }

  return DecodedMesh(
    positions: unit.mm == 1 && !yUp ? mesh.positions : convert(mesh.positions, unit.mm),
    normals: yUp ? convert(mesh.normals, 1) : mesh.normals,
    uvs: mesh.uvs,
    sourceTriangleCount: mesh.sourceTriangleCount,
  );
}

(List<double>, List<double>) _bounds(Float32List positions) {
  final min = [double.infinity, double.infinity, double.infinity];
  final max = [double.negativeInfinity, double.negativeInfinity, double.negativeInfinity];
  for (var i = 0; i < positions.length; i++) {
    final value = positions[i];
    if (!value.isFinite) throw MeshImportError('The file is damaged: one of its points is not a number.');
    if (value < min[i % 3]) min[i % 3] = value;
    if (value > max[i % 3]) max[i % 3] = value;
  }
  return (min, max);
}

/// Binary STL of every triangle, in one block of memory: the mesh viewer's encoder builds several copies, too much for a full mesh.
Uint8List encodeSliceStl(Float32List positions) {
  final triangles = positions.length ~/ 9;
  final out = ByteData(84 + triangles * 50);
  const title = 'DIDSA slicer part';
  for (var i = 0; i < title.length; i++) {
    out.setUint8(i, title.codeUnitAt(i));
  }
  out.setUint32(80, triangles, Endian.little);
  for (var t = 0; t < triangles; t++) {
    // The facet normal is left at zero, which means "work it out from the corners".
    final at = 84 + t * 50 + 12;
    for (var i = 0; i < 9; i++) {
      out.setFloat32(at + i * 4, positions[t * 9 + i], Endian.little);
    }
  }
  return out.buffer.asUint8List();
}
