import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/viewport3d/selection_filter.dart';

void main() {
  group('SelectionFilterState.defaults', () {
    test('vertex, edge, and face default on; body defaults off', () {
      const state = SelectionFilterState.defaults;
      expect(state.vertex, isTrue);
      expect(state.edge, isTrue);
      expect(state.face, isTrue);
      expect(state.body, isFalse);
    });

    test('C1: sketchPoint and sketchLine default on, mirroring vertex/edge/face', () {
      const state = SelectionFilterState.defaults;
      expect(state.sketchPoint, isTrue);
      expect(state.sketchLine, isTrue);
    });

    test('on-device feedback: plane defaults on, mirroring vertex/edge/face', () {
      const state = SelectionFilterState.defaults;
      expect(state.plane, isTrue);
    });

    test(
        'on-device feedback ("the patterned circle under the cursor is not highlighted and will not select"): '
        'sketchPatternMirrorInstance defaults off, unlike every sibling sketchXxx field', () {
      const state = SelectionFilterState.defaults;
      expect(state.sketchPatternMirrorInstance, isFalse);
    });

    test(
        'Assembly support Phase 4: component defaults on, unlike body - a real hit-test '
        '(hitTestComponentInstances) exists from this same phase, unlike body\'s own '
        '"wired but inert" history', () {
      const state = SelectionFilterState.defaults;
      expect(state.component, isTrue);
    });
  });

  group('SelectionFilterState.copyWith', () {
    test('changes only the specified field, leaving the rest untouched', () {
      const state = SelectionFilterState.defaults;
      final next = state.copyWith(vertex: false);
      expect(next.vertex, isFalse);
      expect(next.edge, isTrue);
      expect(next.face, isTrue);
      expect(next.body, isFalse);
    });

    test('omitted fields keep their current value, not a default', () {
      const state = SelectionFilterState(vertex: false, edge: false, face: true, body: true);
      final next = state.copyWith(face: false);
      expect(next.vertex, isFalse);
      expect(next.edge, isFalse);
      expect(next.face, isFalse);
      expect(next.body, isTrue);
    });

    test('every field can be set independently in one call', () {
      const state = SelectionFilterState.defaults;
      final next = state.copyWith(vertex: false, edge: false, face: false, body: true);
      // curveFeature must be spelled out explicitly here: `.defaults` sets it
      // true (unlike the bare constructor's own false default - see that
      // field's own doc comment), and copyWith above never touches it, so
      // the expected literal has to match `.defaults`'s value, not fall
      // back to the constructor's.
      expect(
        next,
        // Origin O3a: the Origin point and axes are on in `.defaults` too (off in the bare constructor).
        const SelectionFilterState(
            vertex: false, edge: false, face: false, body: true, curveFeature: true, originPoint: true, originAxis: true),
      );
    });

    test('C1: sketchPoint/sketchLine can be set independently, leaving the rest untouched', () {
      const state = SelectionFilterState.defaults;
      final next = state.copyWith(sketchPoint: false, sketchLine: false);
      expect(next.sketchPoint, isFalse);
      expect(next.sketchLine, isFalse);
      expect(next.vertex, isTrue);
      expect(next.edge, isTrue);
      expect(next.face, isTrue);
      expect(next.body, isFalse);
    });

    test('on-device feedback: plane can be set independently, leaving the rest untouched', () {
      const state = SelectionFilterState.defaults;
      final next = state.copyWith(plane: false);
      expect(next.plane, isFalse);
      expect(next.vertex, isTrue);
      expect(next.edge, isTrue);
      expect(next.face, isTrue);
      expect(next.body, isFalse);
    });

    test('Origin O3a: originPoint / originAxis are on by default and can be set independently', () {
      const state = SelectionFilterState.defaults;
      expect((state.originPoint, state.originAxis), (true, true));
      const bare = SelectionFilterState(vertex: true, edge: true, face: true, body: true);
      expect((bare.originPoint, bare.originAxis), (false, false),
          reason: 'a tool filter takes the Origin only when it names it');
      final next = state.copyWith(originAxis: false);
      expect((next.originPoint, next.originAxis, next.plane, next.vertex), (true, false, true, true));
      expect(next == state, isFalse);
    });

    test('sketchPatternMirrorInstance can be set independently, leaving the rest untouched', () {
      const state = SelectionFilterState.defaults;
      final next = state.copyWith(sketchPatternMirrorInstance: true);
      expect(next.sketchPatternMirrorInstance, isTrue);
      expect(next.vertex, isTrue);
      expect(next.edge, isTrue);
      expect(next.face, isTrue);
      expect(next.body, isFalse);
    });

    test('Assembly support Phase 4: component can be set independently, leaving the rest untouched', () {
      const state = SelectionFilterState.defaults;
      final next = state.copyWith(component: false);
      expect(next.component, isFalse);
      expect(next.vertex, isTrue);
      expect(next.edge, isTrue);
      expect(next.face, isTrue);
      expect(next.body, isFalse);
    });
  });

  group('SelectionFilterState equality', () {
    test('two states with the same fields are equal', () {
      const a = SelectionFilterState(vertex: true, edge: false, face: true, body: false);
      const b = SelectionFilterState(vertex: true, edge: false, face: true, body: false);
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('states differing in any single field are not equal', () {
      const base = SelectionFilterState(vertex: true, edge: true, face: true, body: false);
      expect(base, isNot(base.copyWith(vertex: false)));
      expect(base, isNot(base.copyWith(edge: false)));
      expect(base, isNot(base.copyWith(face: false)));
      expect(base, isNot(base.copyWith(body: true)));
      expect(base, isNot(base.copyWith(sketchPoint: false)));
      expect(base, isNot(base.copyWith(sketchLine: false)));
      expect(base, isNot(base.copyWith(plane: false)));
      expect(base, isNot(base.copyWith(sketchPatternMirrorInstance: true)));
      expect(base, isNot(base.copyWith(component: false)));
    });
  });
}
