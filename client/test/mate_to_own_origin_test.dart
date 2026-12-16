import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/viewport3d/component_context_menu.dart';
import 'package:didsa_cad_client/viewport3d/mate_to_own_origin.dart';

// Origin O7: the New Mate tool refuses a grounded component against the open part's own Origin before sending it (the backend would store the mate and
// solve nothing).

MateEntityRefDto _ownOriginPlane() => const MateEntityRefDto(occurrenceId: '', planeRef: PlaneRefDto(fixedPlane: 'XY'));
MateEntityRefDto _ownOriginAxis() => MateEntityRefDto(occurrenceId: '', axisRef: AxisRefDto.fixed('z'));
MateEntityRefDto _ownOriginPoint() => const MateEntityRefDto(occurrenceId: '', pointRef: PointRefDto(fixedPoint: 'origin'));
MateEntityRefDto _face(String occurrenceId) => MateEntityRefDto(
      occurrenceId: occurrenceId,
      subshapeRef: const SubShapeRefDto(bodyId: 'b', shapeType: 'face', index: 0),
    );
MateEntityRefDto _componentOriginPlane(String occurrenceId) =>
    MateEntityRefDto(occurrenceId: occurrenceId, planeRef: const PlaneRefDto(fixedPlane: 'XY'));

void main() {
  bool grounded(Set<String> ids, String id) => ids.contains(id);

  test('the words are Mate to origin\'s: grounded, Float it first', () {
    expect(kGroundedMateToOwnOriginMessage, contains(kGroundedMateToOriginReason));
    expect(kGroundedMateToOwnOriginMessage, isNot(contains('mate the other part')));
  });

  test('a grounded component against the part\'s own Origin plane, axis or point is refused, whichever side it is picked on', () {
    final ids = {'plate'};
    for (final origin in [_ownOriginPlane(), _ownOriginAxis(), _ownOriginPoint()]) {
      expect(groundedMateToOwnOriginRefusal([_face('plate'), origin], (id) => grounded(ids, id)), kGroundedMateToOwnOriginMessage);
      expect(groundedMateToOwnOriginRefusal([origin, _face('plate')], (id) => grounded(ids, id)), kGroundedMateToOwnOriginMessage);
    }
    // the component's own Origin item is a component pick like any other
    expect(groundedMateToOwnOriginRefusal([_componentOriginPlane('plate'), _ownOriginPlane()], (id) => grounded(ids, id)),
        kGroundedMateToOwnOriginMessage);
  });

  test('a component inside a sub-assembly is as grounded as the sub-assembly that places it', () {
    expect(groundedMateToOwnOriginRefusal([_face('outer/inner'), _ownOriginPlane()], (id) => id == 'outer'), kGroundedMateToOwnOriginMessage);
    expect(groundedMateToOwnOriginRefusal([_face('outer/inner'), _ownOriginPlane()], (id) => id == 'inner'), isNull);
  });

  test('a floating component is not refused: the solver moves it', () {
    expect(groundedMateToOwnOriginRefusal([_face('arm'), _ownOriginPlane()], (id) => id == 'plate'), isNull);
    // one grounded, one floating, both components: the Origin is not involved
    expect(groundedMateToOwnOriginRefusal([_face('plate'), _face('arm')], (id) => id == 'plate'), isNull);
  });

  test('only the part\'s own Origin counts: not its other geometry, nor a component\'s own Origin', () {
    final ids = {'plate'};
    // a face of the part's own bodies (occurrence "") is not an Origin item
    expect(groundedMateToOwnOriginRefusal([_face('plate'), _face('')], (id) => grounded(ids, id)), isNull);
    expect(isOwnOriginReference(_face('')), isFalse);
    expect(isOwnOriginReference(_ownOriginPlane()), isTrue);
    expect(isOwnOriginReference(_ownOriginAxis()), isTrue);
    expect(isOwnOriginReference(_ownOriginPoint()), isTrue);
    expect(isOwnOriginReference(_componentOriginPlane('plate')), isFalse);
    // no Origin item at all
    expect(groundedMateToOwnOriginRefusal(const [], (id) => true), isNull);
  });
}
