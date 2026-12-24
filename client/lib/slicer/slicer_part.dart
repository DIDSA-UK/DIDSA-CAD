/// Opening a model file for printing: the full mesh in millimetres with z up, a copy of it on the disk to send, and one to draw.
///
/// The slicer always gets every triangle. Only the drawn copy may be thinned, as in the mesh viewer.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, visibleForTesting;
import 'package:vector_math/vector_math.dart' as vm;

import '../mesh_viewer/mesh_data.dart';
import 'design_link.dart';
import 'part_placement.dart';
import 'slicer_format.dart' show formatNumber;

/// What the app reads by itself.
const Set<String> kSlicerFileTypes = {'stl', 'obj', 'ply', 'gltf', 'glb'};

/// What a server has to read, and the server's word for it.
const Map<String, String> kServerFileKinds = {'step': 'step', 'stp': 'step', 'iges': 'iges', 'igs': 'iges', 'didsa': 'didsa', 'didsaprt': 'didsa', 'didsacad': 'didsa'};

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

/// Which way up a file's numbers are, and whether the part is to be its mirror image, left and right swapped.
class ModelPose {
  const ModelPose({required this.yUp, this.mirrored = false});

  /// glTF has y up. The other formats do not say, and models to print nearly always have z up.
  factory ModelPose.usual(String extension) => ModelPose(yUp: extension == 'gltf' || extension == 'glb');

  final bool yUp;
  final bool mirrored;
}

/// Whether a part this size probably had its unit guessed wrong: under 1 mm, or over a metre.
bool sizeLooksWrong(vm.Vector3 sizeMm) {
  final longest = math.max(sizeMm.x, math.max(sizeMm.y, sizeMm.z));
  return longest < 1 || longest > 1000;
}

/// "60 x 40 x 40 mm"
String formatSize(vm.Vector3 size) => '${[size.x, size.y, size.z].map((v) => formatNumber(v, decimals: v < 10 ? 2 : 1)).join(' × ')} mm';

class LoadedModel {
  LoadedModel({this.modelId, required this.name, required this.stl, required this.mesh, required this.min, required this.max, required this.unit, required this.foot});

  static int _made = 0;

  /// Tells it from every other, also from a newer version of the same part.
  final int serial = _made++;

  /// The file's name, as the user knows it.
  final String name;

  /// Every triangle, binary STL, in millimetres and z up: what the server gets.
  final File stl;

  /// The same shape to draw, thinned if it is very large.
  final DecodedMesh mesh;
  final vm.Vector3 min;
  final vm.Vector3 max;
  final ModelUnit unit;

  /// The whole shape's footprint as it stands in its file.
  final Footprint foot;

  /// The server's name for it once it has been sent: once, however many copies of it stand on the plates.
  String? modelId;

  vm.Vector3 get size => max - min;

  /// Going through every triangle would hold the screen up, or the drawn mesh does not have them all: read the file, off the main isolate.
  bool get _heavy => mesh.triangleCount != mesh.sourceTriangleCount || mesh.triangleCount > kLightTriangles;

  /// The footprint the other way up that [tilt] gives, at the size and on the side it has at [like]. At once for a small part.
  FutureOr<Footprint> footprint(Turn3 tilt, {Placement? like}) {
    final scale = like?.scale ?? 1, mirrored = like?.mirrored ?? false;
    return _heavy ? compute(_footprint, (stl.path, tilt, scale, mirrored)) : footprintOf([mesh.positions], tilt, scale: scale, mirrored: mirrored);
  }

  /// The part, standing as at [like], laid on the face a ray meets, in the model's own coordinates. At once for a small part.
  FutureOr<LaidFlat> laidOn(Placement like, vm.Vector3 from, vm.Vector3 direction) {
    // From here on in the sized model's own millimetres, so that a tilt is a rotation and a face has its real size.
    final size = vm.Vector3(like.mirrored ? -like.scale : like.scale, like.scale, like.scale);
    final a = from.clone()..multiply(size), b = direction.clone()..multiply(size);
    return _heavy
        ? compute(_layFlat, (stl.path, like.tilt, like.scale, like.mirrored, [a.x, a.y, a.z], [b.x, b.y, b.z]))
        : layFlat(_sized(() => [mesh.positions], like.scale, like.mirrored), like.tilt, a, b);
  }

  /// A file of it as it is at [like]: for the server's search for ways up, which knows only whole models.
  Future<LoadedModel> sizedAs(Placement like, Directory folder) async {
    final to = _newStl(folder), foot = this.foot;
    await compute(_writeSized, (stl.path, to, like.scale, like.mirrored));
    return LoadedModel(name: name, stl: File(to), mesh: mesh, min: min, max: max, unit: unit, foot: foot);
  }
}

/// Up to this many triangles can be gone through between two pictures.
const int kLightTriangles = 50000;

MeshPieces _sized(MeshPieces mesh, double scale, bool mirrored) => scale == 1 && !mirrored ? mesh : () => sizedPieces(mesh(), scale, mirrored);

Footprint _footprint((String, Turn3, double, bool) of) => footprintOf(stlPieces(File(of.$1)), of.$2, scale: of.$3, mirrored: of.$4);

LaidFlat _layFlat((String, Turn3, double, bool, List<double>, List<double>) of) =>
    layFlat(_sized(() => stlPieces(File(of.$1)), of.$3, of.$4), of.$2, vm.Vector3.array(of.$5), vm.Vector3.array(of.$6));

void _writeSized((String, String, double, bool) of) {
  final from = File(of.$1), out = File(of.$2).openSync(mode: FileMode.write);
  try {
    out.writeFromSync(_stlHead((from.lengthSync() - 84) ~/ 50));
    for (final piece in sizedPieces(stlPieces(from), of.$3, of.$4)) {
      if (of.$4) {
        // A mirror image is inside out until each triangle runs the other way round.
        for (var i = 0; i + 8 < piece.length; i += 9) {
          for (var k = 0; k < 3; k++) {
            final kept = piece[i + 3 + k];
            piece[i + 3 + k] = piece[i + 6 + k];
            piece[i + 6 + k] = kept;
          }
        }
      }
      out.writeFromSync(_facets(piece, 0, piece.length ~/ 9));
    }
  } finally {
    out.closeSync();
  }
}

/// A model on the plate.
class PlatePart {
  PlatePart({required this.id, required this.model, required this.placement, this.source, String? name, int? link})
      : name = name ?? model.name,
        link = link ?? id;

  /// Ours, for telling parts apart. Never sent.
  final int id;

  /// Another one after Update. Only the controller changes this and the next four.
  LoadedModel model;

  /// The body it is in a design, if it was sent from one.
  DesignLink? source;

  /// As the user knows it.
  String name;

  /// Copies with the same one stay the same size and the same way up.
  int link;

  /// Arrange leaves it where it is.
  bool kept = false;

  /// Only the controller changes it.
  Placement placement;

  /// What is wrong with where it stands, kept up to date by the controller.
  PlateProblem? problem;

  /// The parts it overlaps, if that is the problem.
  List<PlatePart> overlapping = const [];

  /// Takes the model from its own millimetres to the plate's.
  vm.Matrix4 get matrix => placement.matrix;

  /// [matrix] as the API wants it: the first three rows, row by row.
  List<double> get rows => placement.rows;

  /// How high the part reaches above the plate.
  double get topMm => placement.foot.height;
}

class _LoadRequest {
  const _LoadRequest(this.path, this.extension, this.unit, this.pose, this.stlPath, this.maxDrawn);

  final String path;
  final String extension;
  final ModelUnit unit;
  final ModelPose pose;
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
  ModelPose? pose,
}) async {
  final request = _LoadRequest(path, extension, unit, pose ?? ModelPose.usual(extension), _newStl(folder), maxDrawnTriangles);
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
  ModelPose? pose,
}) {
  final request = _LoadRequest(path, extension, unit, pose ?? ModelPose.usual(extension), _newStl(folder), maxDrawnTriangles);
  return _loaded(request, name, _load(request));
}

/// Opens a file that [loadModel] wrote on another day, as it is.
Future<LoadedModel> reopenModel(File stl, {required String name, required ModelUnit unit, required int maxDrawnTriangles}) async =>
    _loaded(_LoadRequest(stl.path, 'stl', unit, const ModelPose(yUp: false), stl.path, maxDrawnTriangles), name, await compute(_reopen, (stl.path, maxDrawnTriangles)));

/// [reopenModel] on this isolate, for tests.
@visibleForTesting
LoadedModel reopenModelHere(File stl, {required String name, required ModelUnit unit, required int maxDrawnTriangles}) =>
    _loaded(_LoadRequest(stl.path, 'stl', unit, const ModelPose(yUp: false), stl.path, maxDrawnTriangles), name, _reopen((stl.path, maxDrawnTriangles)));

_Read _reopen((String, int) of) {
  final bytes = File(of.$1).readAsBytesSync();
  if (!isBinaryStl(bytes)) throw MeshImportError('The file is damaged.');
  final data = ByteData.sublistView(bytes), triangles = data.getUint32(80, Endian.little);
  _checkCount(triangles);
  final (min, max) = _noBounds();
  for (var t = 0; t < triangles; t++) {
    for (var i = 0; i < 9; i++) {
      _grow(min, max, i % 3, data.getFloat32(84 + t * 50 + 12 + i * 4, Endian.little));
    }
  }
  return (decodeStl(bytes, maxTriangles: of.$2), min, max, footprintOf(stlPieces(File(of.$1)), kUpright));
}

int _written = 0;

/// Names that are new also after the app was closed: the folder may be a saved plate's.
final String _run = DateTime.now().microsecondsSinceEpoch.toRadixString(36);

String _newStl(Directory folder) => '${folder.path}${Platform.pathSeparator}part-$_run-${_written++}.stl';

LoadedModel _loaded(_LoadRequest request, String name, _Read read) {
  final (mesh, min, max, foot) = read;
  return LoadedModel(
    name: name,
    stl: File(request.stlPath),
    mesh: mesh,
    min: vm.Vector3(min[0], min[1], min[2]),
    max: vm.Vector3(max[0], max[1], max[2]),
    unit: request.unit,
    foot: foot,
  );
}

/// To draw, the lowest and highest corner, and the footprint.
typedef _Read = (DecodedMesh, List<double>, List<double>, Footprint);

_Read _load(_LoadRequest request) {
  final bytes = File(request.path).readAsBytesSync();
  if (request.extension == 'stl' && isBinaryStl(bytes)) return _loadBinaryStl(bytes, request);
  final decoded = switch (request.extension) {
    'stl' => decodeStl(bytes),
    'ply' => decodePly(bytes),
    'obj' => decodeObj(String.fromCharCodes(bytes)),
    'gltf' || 'glb' => decodeGltf(bytes),
    final other => throw MeshImportError('The slicer cannot open ".$other" files.'),
  };
  _checkCount(decoded.triangleCount);
  final mesh = toPrintSpace(decoded, unit: request.unit, pose: request.pose);
  final (min, max) = _bounds(mesh.positions);
  _writeStl(File(request.stlPath), mesh.positions);
  return (decimateToTriangleBudget(mesh, request.maxDrawn), min, max, footprintOf([mesh.positions], kUpright));
}

void _checkCount(int triangles) {
  if (triangles == 0) throw MeshImportError('There is no shape in this file.');
  if (triangles > kMaxSliceTriangles) {
    throw MeshImportError('It has ${(triangles / 1e6).toStringAsFixed(1)} million triangles. The slicer takes up to ${(kMaxSliceTriangles / 1e6).toStringAsFixed(1)} million.');
  }
}

/// Whether [decodeStl] would read these bytes as a binary STL.
bool isBinaryStl(Uint8List bytes) => bytes.length >= 84 && bytes.length == 84 + ByteData.sublistView(bytes).getUint32(80, Endian.little) * 50;

/// The usual and the largest case: worked out in the file's own bytes, so that the full mesh is in memory once and only the drawn
/// triangles are unpacked.
_Read _loadBinaryStl(Uint8List bytes, _LoadRequest request) {
  final data = ByteData.sublistView(bytes);
  final triangles = data.getUint32(80, Endian.little);
  _checkCount(triangles);
  final scale = request.unit.mm, pose = request.pose;
  final (min, max) = _noBounds();
  for (var t = 0; t < triangles; t++) {
    final at = 84 + t * 50 + 12;
    if (pose.yUp || pose.mirrored) _poseTriangle(data, at, pose);
    for (var i = 0; i < 9; i++) {
      if (scale != 1) data.setFloat32(at + i * 4, data.getFloat32(at + i * 4, Endian.little) * scale, Endian.little);
      _grow(min, max, i % 3, data.getFloat32(at + i * 4, Endian.little));
    }
  }
  final drawn = decodeStl(bytes, maxTriangles: request.maxDrawn);
  // Not the file's own title or facet normals: some start like a text STL, or are wrong.
  bytes.setRange(0, 80, _stlTitle());
  for (var t = 0; t < triangles; t++) {
    bytes.fillRange(84 + t * 50, 84 + t * 50 + 12, 0);
    bytes.fillRange(84 + t * 50 + 48, 84 + t * 50 + 50, 0);
  }
  File(request.stlPath).writeAsBytesSync(bytes);
  return (drawn, min, max, footprintOf(stlPieces(File(request.stlPath)), kUpright));
}

/// The corners at [at]. The facet normal before them is dropped: it is not turned with them, and is worked out from them when it is zero.
void _poseTriangle(ByteData data, int at, ModelPose pose) {
  for (var i = 1; i <= 3; i++) {
    data.setFloat32(at - i * 4, 0, Endian.little);
  }
  final p = [for (var i = 0; i < 9; i++) data.getFloat32(at + i * 4, Endian.little)];
  for (var corner = 0; corner < 3; corner++) {
    // The other way round when mirrored, as in [toPrintSpace].
    final from = (pose.mirrored ? 2 - corner : corner) * 3, to = at + corner * 12;
    data
      ..setFloat32(to, pose.mirrored ? -p[from] : p[from], Endian.little)
      ..setFloat32(to + 4, pose.yUp ? -p[from + 2] : p[from + 1], Endian.little)
      ..setFloat32(to + 8, pose.yUp ? p[from + 1] : p[from + 2], Endian.little);
  }
}

/// [mesh] in millimetres with z up, without its textures.
DecodedMesh toPrintSpace(DecodedMesh mesh, {required ModelUnit unit, required ModelPose pose}) {
  final yUp = pose.yUp;
  if (pose.mirrored) return _mirrored(toPrintSpace(mesh, unit: unit, pose: ModelPose(yUp: yUp)));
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

/// Left and right swapped. Each triangle then runs the other way round, or the part would be inside out.
DecodedMesh _mirrored(DecodedMesh mesh) {
  Float32List swap(Float32List from, int size, {bool flip = false}) {
    final out = Float32List(from.length);
    for (var t = 0; t + size * 3 <= from.length; t += size * 3) {
      for (var i = 0; i < size * 3; i++) {
        final value = from[t + (2 - i ~/ size) * size + i % size];
        out[t + i] = flip && i % size == 0 ? -value : value;
      }
    }
    return out;
  }

  return DecodedMesh(
    positions: swap(mesh.positions, 3, flip: true),
    normals: swap(mesh.normals, 3, flip: true),
    uvs: swap(mesh.uvs, 2),
    sourceTriangleCount: mesh.sourceTriangleCount,
  );
}

(List<double>, List<double>) _noBounds() => (List.filled(3, double.infinity), List.filled(3, double.negativeInfinity));

void _grow(List<double> min, List<double> max, int axis, double value) {
  if (!value.isFinite) throw MeshImportError('The file is damaged: one of its points is not a number.');
  if (value < min[axis]) min[axis] = value;
  if (value > max[axis]) max[axis] = value;
}

(List<double>, List<double>) _bounds(Float32List positions) {
  final (min, max) = _noBounds();
  for (var i = 0; i < positions.length; i++) {
    _grow(min, max, i % 3, positions[i]);
  }
  return (min, max);
}

Uint8List _stlTitle() => Uint8List(80)..setAll(0, 'DIDSA slicer part'.codeUnits);

Uint8List _stlHead(int triangles) {
  final head = Uint8List(84)..setAll(0, _stlTitle());
  ByteData.sublistView(head).setUint32(80, triangles, Endian.little);
  return head;
}

/// Binary STL of every triangle.
Uint8List encodeSliceStl(Float32List positions) {
  final triangles = positions.length ~/ 9;
  return (BytesBuilder(copy: false)
        ..add(_stlHead(triangles))
        ..add(_facets(positions, 0, triangles)))
      .takeBytes();
}

/// [encodeSliceStl] to a file, a piece at a time: a full mesh would not fit in memory twice on every phone.
void _writeStl(File file, Float32List positions) {
  const piece = 50000;
  final triangles = positions.length ~/ 9;
  final out = file.openSync(mode: FileMode.write);
  try {
    out.writeFromSync(_stlHead(triangles));
    for (var from = 0; from < triangles; from += piece) {
      out.writeFromSync(_facets(positions, from, math.min(from + piece, triangles)));
    }
  } finally {
    out.closeSync();
  }
}

Uint8List _facets(Float32List positions, int from, int to) {
  final out = ByteData((to - from) * 50);
  for (var t = from; t < to; t++) {
    // The facet normal is left at zero, which means "work it out from the corners".
    final at = (t - from) * 50 + 12;
    for (var i = 0; i < 9; i++) {
      out.setFloat32(at + i * 4, positions[t * 9 + i], Endian.little);
    }
  }
  return out.buffer.asUint8List();
}
