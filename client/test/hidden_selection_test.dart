// The see-through look of what is selected and hidden (`hidden_selection.dart`): which things are ghosted, and in what colour. What is
// drawn needs a GPU (`part_viewport_test.dart`, skipped without one); what the screen hands the viewport is in `part_screen_test.dart`.
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/viewport3d/hidden_selection.dart';
import 'package:didsa_cad_client/viewport3d/origin_items.dart';

void main() {
  AssemblyOccurrenceInstanceDto instance(List<String> path, {bool hidden = false}) =>
      AssemblyOccurrenceInstanceDto(
        occurrencePath: path,
        partId: 'p',
        worldTransform: RigidTransformDto(translation: const [0, 0, 0], rotationAxis: const [0, 0, 1], rotationAngleDegrees: 0),
        hidden: hidden,
      );

  test('a ghost keeps the selected colour and changes only how solid it is', () {
    final c = hiddenSelectionColor(vm.Vector4(0.1, 0.4, 0.9, 1), kHiddenSelectionFaceOpacity);
    expect([c.x, c.y, c.z], [closeTo(0.1, 1e-6), closeTo(0.4, 1e-6), closeTo(0.9, 1e-6)]);
    expect(c.w, closeTo(kHiddenSelectionFaceOpacity, 1e-6));
    expect(kHiddenSelectionFaceOpacity, lessThan(kHiddenSelectionLineOpacity), reason: 'thin lines need more to be seen');
  });

  test('hidden placed instances are named by their path; the focused one is left to its own bodies', () {
    final instances = [
      instance(['a']),
      instance(['b'], hidden: true),
      instance(['c', 'd'], hidden: true),
    ];
    expect(hiddenInstanceKeys(instances), {'b', 'c/d'});
    expect(hiddenInstanceKeys(instances, focusedPath: ['c', 'd']), {'b'});
    expect(hiddenInstanceKeys(instances, focusedPath: ['c']), {'b', 'c/d'});
  });

  test('a hidden Origin item is drawn only while it is selected', () {
    expect(originItemDrawn('x', hidden: {}, selected: {}), isTrue);
    expect(originItemDrawn('x', hidden: {'x'}, selected: {}), isFalse);
    expect(originItemDrawn('x', hidden: {'x'}, selected: {'x'}), isTrue);
    expect(originItemDrawn('y', hidden: {'x', 'y'}, selected: {'x'}), isFalse);
  });

  test("a hidden sketch's lines are placed with the focused part", () {
    final segments = [(vm.Vector3(0, 0, 0), vm.Vector3(10, 0, 0))];
    expect(placeSegments(segments, null), segments);
    final placed = placeSegments(segments, vm.Matrix4.translationValues(100, 0, 0)..rotateZ(1.5707963267948966));
    expect(placed.single.$1.distanceTo(vm.Vector3(100, 0, 0)), lessThan(1e-4));
    expect(placed.single.$2.distanceTo(vm.Vector3(100, 10, 0)), lessThan(1e-4));
    expect(segments.single.$2, vm.Vector3(10, 0, 0), reason: 'the sketch itself is not moved');
  });
}
