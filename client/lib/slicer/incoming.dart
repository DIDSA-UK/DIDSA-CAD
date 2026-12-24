/// What another screen sends to the slicer.
library;

import 'design_link.dart';
import 'place_as.dart';
import 'slicer_part.dart';

sealed class SlicerIncoming {
  const SlicerIncoming();
}

/// Bodies of the design open in 3D modelling, and what is to become of them when there are several.
class IncomingBodies extends SlicerIncoming {
  const IncomingBodies(this.design, this.bodies, {this.placeAs = PlaceAs.apart});

  final OpenDesign design;
  final List<BodyRef> bodies;
  final PlaceAs placeAs;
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
