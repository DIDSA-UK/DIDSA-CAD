/// The mesh viewer's Send to slicer: the file that was opened, whole, the way up and round that it is shown.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../slicer/incoming.dart';
import '../slicer/slicer_files.dart' show kSlicerFolder;
import '../slicer/slicer_part.dart';
import 'mesh_data.dart' show MeshUpAxis;

/// A file with [axis] up, mirrored or not, as [applyUpAxis] and [applyMirror] show it. The viewer has y up and the plate z: one quarter
/// turn, which the slicer does for a file with y up.
ModelPose poseShown(MeshUpAxis axis, bool mirror) => ModelPose(yUp: axis == MeshUpAxis.y, mirrored: mirror);

/// The file on the viewer's screen. A STEP or IGES file is one that the server turned into a mesh, kept beside the temporary files for as
/// long as it is shown.
class ShownFile {
  const ShownFile._(this.path, this.name, this.extension, this._ours);

  static Future<ShownFile> of(String path, String name, String extension, {Uint8List? converted, Future<Directory> Function()? folder}) async {
    if (converted == null) return ShownFile._(path, name, extension, null);
    final own = await (await (folder ?? getTemporaryDirectory)()).createTemp(kSlicerFolder);
    final file = File('${own.path}${Platform.pathSeparator}shown.glb');
    await file.writeAsBytes(converted);
    return ShownFile._(file.path, name, 'glb', own);
  }

  final String path;
  final String name;
  final String extension;
  final Directory? _ours;

  /// The server leaves a converted file in millimetres. What the others are in the slicer finds out, or asks.
  SlicerIncoming incoming(MeshUpAxis axis, bool mirror) =>
      IncomingFile(path: path, name: name, extension: extension, pose: poseShown(axis, mirror), unit: _ours == null ? null : ModelUnit.millimetres);

  void close() => unawaited(_ours?.delete(recursive: true).then((_) {}, onError: (_) {}));
}
