import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show CustomPainter;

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

  void fingerDown();

  /// In logical pixels, already slowed down as every cursor swipe is.
  void swiped(double dx, double dy);

  void mouseAt(double x, double y);

  /// A tap anywhere, or a click.
  void tapped();

  /// The user asked to see everything (a double middle click).
  void fitAsked();

  /// Painted over the scene, for the view last given to [viewChanged].
  CustomPainter get painter;
}
