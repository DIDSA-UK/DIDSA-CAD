import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show CustomPainter;
import 'package:vector_math/vector_math_64.dart' show Vector3;

import '../sketch3d/view_fit.dart';

/// A cursor in free space, without a plane, for `PartViewport.spaceCursor`. The viewport turns fingers and the mouse into these calls, as it
/// does for its other cursors, and hands out its camera as a [SketchView] (an `Aim` for any place, and mm per pixel). It knows nothing of what
/// is drawn: whoever implements this does, and keeps the cursor's place too.
abstract interface class SpaceCursor {
  /// Tells the viewport to paint [painter]'s picture again. The 3D scene is left alone.
  Listenable get changes;

  /// One finger, or the left mouse button, turns the view now: no cursor calls come.
  bool get turns;

  /// The camera moved, or the viewport changed size. Called while the viewport builds: do not rebuild anything from in here.
  void viewChanged(SketchView view);

  /// The user moves or zooms the view: from now on it is theirs.
  void viewMovedByHand();

  /// The first finger, at a place in the view.
  void fingerDown(double x, double y);

  /// In logical pixels, already slowed down as every cursor swipe is. [x] and [y]: where the finger itself is now.
  void swiped(double dx, double dy, double x, double y);

  void mouseAt(double x, double y);

  /// The left button, after [mouseAt] for the same place. Until it is up, [mouseAt] is a drag.
  void mouseDown(double x, double y);

  /// A tap anywhere, or a click. Then [released] does not come.
  void tapped(double x, double y);

  /// The finger or the button is up after a drag.
  void released();

  /// What the finger or the button was doing does not count: a second finger came, or the system took the pointer.
  void interrupted();

  /// The user asked to see everything (a double middle click).
  void fitAsked();

  /// Every line there is, from end to end, and every point as a line without length. The viewport turns the view about what can be seen of
  /// them, and takes its zoom limits from them.
  Iterable<(Vector3, Vector3)> get drawn;

  /// Painted over the scene, for the view last given to [viewChanged].
  CustomPainter get painter;
}
