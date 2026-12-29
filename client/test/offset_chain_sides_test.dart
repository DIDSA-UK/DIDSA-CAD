import 'package:didsa_cad_client/sketch/offset_chain_sides.dart';
import 'package:flutter_test/flutter_test.dart';

OffsetChainMember _line(String id, String from, String to) => (id: id, startCorner: from, endCorner: to, isArc: false);
OffsetChainMember _arc(String id, String from, String to) => (id: id, startCorner: from, endCorner: to, isArc: true);

void main() {
  test('three connected Lines drawn in mixed directions go to one side (bug report 2026-12-29)', () {
    // The right Line goes up from the corner the bottom Line leaves; the left Line carries on from the bottom one.
    expect(
      offsetChainSides([_line('right', 'br', 'tr'), _line('bottom', 'br', 'bl'), _line('left', 'bl', 'tl')]),
      {'right': 1, 'bottom': -1, 'left': -1},
    );
  });

  test('the first Line given signs the chain', () {
    expect(
      offsetChainSides([_line('bottom', 'br', 'bl'), _line('right', 'br', 'tr'), _line('left', 'bl', 'tl')]),
      {'right': -1, 'bottom': 1, 'left': 1},
    );
  });

  test('a tangent Arc shrinks where its Lines go inwards, whichever way they were drawn', () {
    // Counter-clockwise round a convex corner: the left of the walk is inside, and an Arc's own + is outside.
    expect(offsetChainSides([_line('a', '1', '2'), _arc('arc', '2', '3'), _line('b', '3', '4')]), {'a': 1, 'arc': -1, 'b': 1});
    expect(offsetChainSides([_line('a', '2', '1'), _arc('arc', '2', '3'), _line('b', '3', '4')]), {'a': 1, 'arc': 1, 'b': -1});
    expect(offsetChainSides([_arc('arc', '2', '3'), _line('b', '4', '3')]), {'b': 1, 'arc': 1});
  });

  test('Arcs alone: the first one signs the chain', () {
    expect(offsetChainSides([_arc('a', '1', '2'), _arc('b', '2', '3')]), {'a': 1, 'b': 1});
    expect(offsetChainSides([_arc('a', '1', '2'), _arc('b', '3', '2')]), {'a': 1, 'b': -1});
  });

  test('a closed chain, a branch and separate entities', () {
    expect(offsetChainSides([_line('a', '1', '2'), _line('b', '3', '2'), _line('c', '3', '1')]), {'a': 1, 'b': -1, 'c': 1});
    expect(offsetChainSides([_line('a', '1', 'x'), _line('b', '2', 'x'), _line('c', '3', 'x')]), {'a': 1, 'b': 1, 'c': 1});
    expect(offsetChainSides([_line('a', '1', '2'), _line('b', '4', '3')]), {'a': 1, 'b': 1});
    expect(offsetChainSides([_line('chord', '1', '2'), _arc('arc', '1', '2')]), {'chord': 1, 'arc': 1});
  });
}
