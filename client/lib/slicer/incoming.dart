/// What another screen sends to the slicer.
library;

import 'design_link.dart';
import 'slicer_part.dart';

sealed class SlicerIncoming {
  const SlicerIncoming();
}

/// Bodies of the design open in 3D modelling, each to be a part of its own. [together]: side by side as they are in the design.
class IncomingBodies extends SlicerIncoming {
  const IncomingBodies(this.design, this.bodies, {this.together = false});

  final OpenDesign design;
  final List<BodyRef> bodies;
  final bool together;
}

/// A model file. [pose] is how it was shown; [unit] when that is known.
class IncomingFile extends SlicerIncoming {
  const IncomingFile({required this.path, required this.name, required this.extension, this.unit, this.pose});

  final String path;
  final String name;
  final String extension;
  final ModelUnit? unit;
  final ModelPose? pose;
}
