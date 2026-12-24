/// The mesh viewer's Send to slicer: the file that was opened, whole, the way up and round that it is shown.
library;

import '../slicer/incoming.dart';
import '../slicer/slicer_part.dart';
import 'mesh_data.dart' show MeshUpAxis;

/// A file with [axis] up, mirrored or not, as [applyUpAxis] and [applyMirror] show it. The viewer has y up and the plate z: one quarter
/// turn, which the slicer does for a file with y up.
ModelPose poseShown(MeshUpAxis axis, bool mirror) => ModelPose(yUp: axis == MeshUpAxis.y, mirrored: mirror);

/// The file on the viewer's screen, itself: of a STEP or IGES file the viewer shows a mesh that is far too coarse to print, and the slicer has
/// the server make a fine one.
class ShownFile {
  const ShownFile(this.path, this.name, this.extension);

  final String path;
  final String name;
  final String extension;

  /// What unit it is in the slicer finds out, or asks.
  SlicerIncoming incoming(MeshUpAxis axis, bool mirror) => IncomingFile(path: path, name: name, extension: extension, pose: poseShown(axis, mirror));
}
