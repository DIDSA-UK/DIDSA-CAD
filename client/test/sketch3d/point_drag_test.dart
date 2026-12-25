import 'package:didsa_cad_client/sketch3d/point_drag.dart';
import 'package:didsa_cad_client/sketch3d/view_fit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'hand.dart' show near;
import 'portal.dart';

void main() {
  final view = FlatView(width: 390, height: 400, middle: Vector3(300, 200, 0), mmPerPixel: 2);

  /// Pulls `d`, the right foot, to where [to] is on the screen.
  PointDrag pull(Map<String, List<int>> shared, Vector3 to, {bool snap = false}) =>
      PointDrag(portal(), 'd', shared)..moveTo(view.aimAt(view.toScreen(to)), snap: snap);

  test('along the only way it can go', () {
    final d = pull(const {'b': [0, 1, 0], 'c': [2, 1, 0], 'd': [2, 0, 0]}, Vector3(800, 0, 0));
    expect(d.to, near(Vector3(800, 0, 0)));
    // What shares its x goes along.
    expect(d.places.keys, unorderedEquals(['c', 'd']));
    expect(d.places['c'], near(Vector3(800, 400, 0)));
  });

  test('in the plane it is free in, whatever is seen better', () {
    final d = pull(const {'d': [1, 0, 2]}, Vector3(700, 0, 150));
    expect(d.to, near(Vector3(700, 0, 150)));
    expect(pull(const {'d': [1, 2, 0]}, Vector3(700, -80, 0)).to, near(Vector3(700, -80, 0)));
  });

  test('free all ways, in the plane that faces the user most', () {
    final to = pull(const {}, Vector3(700, 50, 0)).to;
    expect([for (var k = 0; k < 3; k++) to[k] == Vector3(600, 0, 0)[k]].where((same) => same), hasLength(1));
    expect(view.toScreen(to).distanceTo(view.toScreen(Vector3(700, 50, 0))), lessThan(0.01));
  });

  test('Snap gives round places, and a small pull none', () {
    final shared = const {'d': [1, 0, 0]};
    expect(pull(shared, Vector3(713, 0, 0), snap: true).to.x % 10, 0);
    expect(pull(shared, Vector3(602, 0, 0), snap: true).places, isEmpty);
  });

  test('which can move', () {
    expect(PointDrag.canMove(const {'d': [0, 0, 0]}, 'd'), isFalse);
    expect(PointDrag.canMove(const {'d': [0, 1, 0]}, 'd'), isTrue);
    expect(PointDrag.canMove(const {}, 'new'), isTrue);
    expect(PointDrag.canMove(const {}, 'origin'), isFalse);
  });
}
