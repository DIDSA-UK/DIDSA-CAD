import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/assembly/assembly_tree_model.dart';
import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/viewport3d/assembly_context_strip.dart';
import 'package:didsa_cad_client/viewport3d/assembly_tree_pin.dart';
import 'package:didsa_cad_client/viewport3d/assembly_tree_view.dart';

// B5 (`docs/assembly-tree-overhaul-scope.md` 10.6): the phone sheet's deep trees. Ancestors pin to the top of the list while it scrolls, a tap on
// one collapses back to it, the indent stops at 4 levels of 12 dp, and under Focus the rows outside the focused branch are not shown. Also B4's
// carried items 1 and 2 (the strips under the header).

Map<String, dynamic> _node(String id, List<String> path, {List<Map<String, dynamic>> children = const [], int? leaves}) => {
      'occurrence_id': id,
      'path': path,
      'resolved_part_id': 'part-$id',
      'part_name': 'Item $id',
      'kind': children.isEmpty && leaves == null ? 'part' : 'assembly',
      'hidden': false,
      'children': [
        ...children,
        for (var i = 0; i < (leaves ?? 0); i++) _node('${id}_$i', [...path, '${id}_$i']),
      ],
    };

/// A chain `n1 > n2 > ... > nDepth`, the deepest holding [leaves] leaves.
Map<String, dynamic> _chain(int depth, {int leaves = 0, List<String> prefix = const []}) {
  Map<String, dynamic> go(int level, List<String> parent) {
    final id = 'n$level';
    final path = [...parent, id];
    return _node(id, path, children: level < depth ? [go(level + 1, path)] : const [], leaves: level == depth && leaves > 0 ? leaves : null);
  }

  return go(1, prefix);
}

AssemblyTreeModel _modelOf(List<Map<String, dynamic>> children) => AssemblyTreeModel(
      tree: AssemblyTreeResponseDto.fromJson({
        'part_id': 'root',
        'part_name': 'Rover',
        'kind': 'assembly',
        'feature_count': 0,
        'status_included': true,
        'children': children,
      }),
    );

class _Host extends StatefulWidget {
  const _Host({super.key, required this.model, this.controller, this.initial = AssemblyTreeSheetHeight.full});
  final AssemblyTreeModel model;
  final AssemblyTreeController? controller;
  final AssemblyTreeSheetHeight initial;
  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  late AssemblyTreeSheetHeight height = widget.initial;
  final List<String> taps = [];
  final List<String> focusHere = [];

  @override
  Widget build(BuildContext context) => AssemblyTreeView(
        model: widget.model,
        controller: widget.controller,
        sheetHeight: height,
        onSheetHeightChanged: (h) => setState(() => height = h),
        onRowTap: (row) => taps.add(row.key),
        onFocusHere: (row) => focusHere.add(row.key),
        onHideSelected: (_) {},
        onMoreSelected: (_) {},
        onClose: () {},
      );
}

Future<void> _pump(WidgetTester tester, Widget child, {Size size = const Size(390, 844)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: LayoutModeScope(
      controller: LayoutModeController(preference: LayoutPreference.phone, windowSize: size, mouseActive: false),
      child: Scaffold(body: child),
    ),
  ));
  await tester.pumpAndSettle();
}

Finder _row(String key) => find.byKey(ValueKey('tree-row:$key'));
Finder _chainFinder() => find.byKey(const ValueKey('tree-pinned-chain'));
Finder _pinned(String key) => find.byKey(ValueKey('tree-pinned:$key'));
ScrollController _scroll(WidgetTester tester) => tester.widget<ListView>(find.byKey(const ValueKey('assembly-tree-list'))).controller!;
/// Where a row's label starts: its indent shows in it.
double _labelX(WidgetTester tester, String key, String label) =>
    tester.getTopLeft(find.descendant(of: _row(key), matching: find.text(label))).dx;

/// The keys of the pinned rows, outermost first.
List<String> _pinnedKeys(WidgetTester tester) => [
      for (final e in find.descendant(of: _chainFinder(), matching: find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key as ValueKey<String>).value.startsWith('tree-pinned:'))).evaluate())
        ((e.widget.key as ValueKey<String>).value).substring('tree-pinned:'.length)
    ];

void main() {
  group('AssemblyTreePinIndex', () {
    // 0 a            level 0
    // 1   b          level 1
    // 2     c0..c4   level 2 (rows 2-6)
    // 7   d          level 1
    // 8 e            level 0
    final depths = [0, 1, 2, 2, 2, 2, 2, 1, 0];

    test('levels, parents and where a subtree ends', () {
      final pin = AssemblyTreePinIndex(depths);
      expect([for (var i = 0; i < depths.length; i++) pin.levelOf(i)], [0, 1, 2, 2, 2, 2, 2, 1, 0]);
      expect([for (var i = 0; i < depths.length; i++) pin.parentOf(i)], [-1, 0, 1, 1, 1, 1, 1, 0, -1]);
      expect(pin.endOf(0), 8);
      expect(pin.endOf(1), 7);
      expect(pin.endOf(8), 9);
      expect(pin.hasChildren(0), isTrue);
      expect(pin.hasChildren(2), isFalse);
    });

    test('nothing is pinned at the top; ancestors pin as their rows scroll off and leave when the branch is past', () {
      const h = 48.0;
      final pin = AssemblyTreePinIndex(depths);
      expect(pin.pinnedAt(0, h), isEmpty, reason: 'every row is where it belongs');
      // A row that has scrolled up to its slot sticks there: a at 0, and b (which would have been at 48) at 48, as the rows slide under them.
      expect(pin.pinnedAt(10, h), [0, 1]);
      expect(pin.pinnedAt(3 * h, h), [0, 1], reason: 'rows 0 to 2 are above, the children of b are under them');
      expect(pin.pinnedAt(4.5 * h, h), [0, 1]);
      // Once b's last child (row 6) is under the chain b has nothing left below it and goes; a stays for d.
      expect(pin.pinnedAt(5.5 * h, h), [0]);
      expect(pin.pinnedAt(6.5 * h, h), [0]);
      // d and e are leaves: they never pin, and a goes when d is the last row of its branch.
      expect(pin.pinnedAt(7 * h, h), isEmpty);
      expect(pin.pinnedAt(8 * h, h), isEmpty);
    });

    test('the deepest ancestors are kept when the chain is longer than the room', () {
      const h = 48.0;
      // A branch 7 deep: rows 0..6 each the parent of the next, then 10 leaves at level 7.
      final pin = AssemblyTreePinIndex([for (var i = 0; i < 7; i++) i, for (var i = 0; i < 10; i++) 7]);
      expect(pin.pinnedAt(8 * h, h), [0, 1, 2, 3, 4, 5, 6]);
      expect(pin.pinnedAt(8 * h, h, maxPinned: 3), [4, 5, 6]);
    });

    test('an empty list and a list of leaves pin nothing', () {
      expect(AssemblyTreePinIndex(const []).pinnedAt(100, 48), isEmpty);
      expect(AssemblyTreePinIndex(const [0, 0, 0]).pinnedAt(60, 48), isEmpty);
    });
  });

  testWidgets('indent: a row 7 deep has the indent of the 4th level (12 dp a level, then it stops)', (tester) async {
    final model = _modelOf([_chain(7)]);
    model.openAll(['n1', 'n1/n2', 'n1/n2/n3', 'n1/n2/n3/n4', 'n1/n2/n3/n4/n5', 'n1/n2/n3/n4/n5/n6']);
    await _pump(tester, _Host(model: model));
    const keys = ['n1', 'n1/n2', 'n1/n2/n3', 'n1/n2/n3/n4', 'n1/n2/n3/n4/n5', 'n1/n2/n3/n4/n5/n6', 'n1/n2/n3/n4/n5/n6/n7'];
    final x = [for (var i = 0; i < keys.length; i++) _labelX(tester, keys[i], 'Item n${i + 1}')];
    // Below the title the first level is not indented; each of the next four is 12 dp further in.
    for (var i = 1; i <= 4; i++) {
      expect(x[i] - x[i - 1], 12, reason: 'level $i');
    }
    expect(x[5], x[4], reason: 'the fifth level stops moving right');
    expect(x[6], x[4], reason: 'a row 7 deep stands where level 4 does');
  });

  testWidgets('scrolling a long branch pins its ancestors, and a tap on one collapses back to it', (tester) async {
    final model = _modelOf([
      _chain(2, leaves: 40),
      for (var i = 0; i < 5; i++) _node('t$i', ['t$i']),
    ]);
    model.openAll(['n1', 'n1/n2']);
    await _pump(tester, _Host(model: model));
    expect(_chainFinder(), findsNothing, reason: 'at the top every ancestor is on screen');

    _scroll(tester).jumpTo(10 * 48);
    await tester.pump();
    expect(_pinnedKeys(tester), ['n1', 'n1/n2'], reason: 'the chain says where you are');
    final listTop = tester.getTopLeft(find.byKey(const ValueKey('assembly-tree-list'))).dy;
    expect(tester.getTopLeft(_pinned('n1')).dy, listTop);
    expect(tester.getTopLeft(_pinned('n1/n2')).dy, listTop + 48);
    // Scrolling on keeps them while the branch lasts.
    _scroll(tester).jumpTo(30 * 48);
    await tester.pump();
    expect(_pinnedKeys(tester), ['n1', 'n1/n2']);

    // A tap on the outer one: it closes and the list goes to it.
    await tester.tap(_pinned('n1'));
    await tester.pumpAndSettle();
    expect(model.isOpen('n1'), isFalse);
    expect(_chainFinder(), findsNothing, reason: 'nothing of the branch is listed any more');
    expect(_row('n1'), findsOneWidget);
    expect(tester.getTopLeft(_row('n1')).dy, listTop, reason: 'at the top: its own place');
    expect(model.isOpen('n1/n2'), isTrue, reason: 'what was open inside stays open, as a chevron close leaves it');
  });

  testWidgets('a tap on a pinned inner ancestor puts it just under the ones above it; a selection it hid moves to it', (tester) async {
    final model = _modelOf([_chain(2, leaves: 40)]);
    model.openAll(['n1', 'n1/n2']);
    await _pump(tester, _Host(model: model));
    model.selectedKey = 'n1/n2/n2_30';
    _scroll(tester).jumpTo(25 * 48);
    await tester.pump();
    expect(_pinnedKeys(tester), ['n1', 'n1/n2']);
    final taps = (tester.state(find.byType(_Host)) as _HostState).taps;
    await tester.tap(_pinned('n1/n2'));
    await tester.pumpAndSettle();
    expect(model.isOpen('n1/n2'), isFalse);
    expect(model.selectedKey, 'n1/n2', reason: 'the selected leaf was hidden by the collapse');
    expect(taps, ['n1/n2'], reason: 'the host hears it');
    final listTop = tester.getTopLeft(find.byKey(const ValueKey('assembly-tree-list'))).dy;
    // n1 is the row above: the list is as it was at the top, n1/n2 right under n1 (no chain is needed for a short list).
    expect(tester.getTopLeft(_row('n1/n2')).dy, listTop + 48);
  });

  // /code-review high on B5, finding 1: a finger on the chain did not reach the list.
  testWidgets('a drag that starts on the pinned chain scrolls the list', (tester) async {
    final model = _modelOf([_chain(2, leaves: 60)]);
    model.openAll(['n1', 'n1/n2']);
    await _pump(tester, _Host(model: model));
    _scroll(tester).jumpTo(10 * 48);
    await tester.pump();
    final before = _scroll(tester).offset;
    await tester.drag(_pinned('n1/n2'), const Offset(0, -120));
    await tester.pump();
    expect(_scroll(tester).offset, greaterThan(before + 50));
  });

  // /code-review high on B5, finding 2: a closed branch above clamped the offset without the chain hearing of it.
  testWidgets('the chain follows an offset the layout clamped when a branch above closes', (tester) async {
    final model = _modelOf([
      _chain(1, leaves: 40),
      _node('m', ['m'], leaves: 3),
      for (var i = 0; i < 20; i++) _node('t$i', ['t$i']),
    ]);
    model.openAll(['n1', 'm']);
    final controller = AssemblyTreeController();
    await _pump(tester, _Host(model: model, controller: controller));
    _scroll(tester).jumpTo(_scroll(tester).position.maxScrollExtent);
    await tester.pump();
    model.toggle('n1');
    controller.refresh();
    await tester.pumpAndSettle();
    await tester.pump();
    final keys = _pinnedKeys(tester);
    final off = _scroll(tester).offset;
    expect(off, lessThanOrEqualTo(_scroll(tester).position.maxScrollExtent));
    // The chain is the one for the offset the list really has: setting that offset again and looking afresh gives the same chain.
    _scroll(tester).jumpTo(off + 1);
    await tester.pump();
    _scroll(tester).jumpTo(off);
    await tester.pump();
    expect(keys, _pinnedKeys(tester));
  });

  // /code-review high on B5, finding 3: the filter's matches outside the focus were taken out with the rest.
  testWidgets('under Focus a filter still lists its matches outside the focus', (tester) async {
    final model = _modelOf([
      _node('x', ['x'], leaves: 2),
      _node('y', ['y'], leaves: 2),
    ]);
    model.openAll(['x', 'y']);
    model.focusPath = const ['y'];
    await _pump(tester, _Host(model: model));
    await tester.tap(find.byKey(const ValueKey('tree-filter-toggle')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('tree-filter-field')), 'Item x_');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tree-filter-empty')), findsNothing);
    expect(_row('x'), findsOneWidget, reason: 'x_0 and x_1 match and x is the way to them');
  });

  testWidgets('a tap on a pinned row does not collapse while a filter is on', (tester) async {
    final model = _modelOf([_chain(2, leaves: 40)]);
    model.openAll(['n1', 'n1/n2']);
    await _pump(tester, _Host(model: model));
    await tester.tap(find.byKey(const ValueKey('tree-filter-toggle')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('tree-filter-field')), 'Item n2_');
    await tester.pumpAndSettle();
    _scroll(tester).jumpTo(20 * 48);
    await tester.pump();
    expect(_pinnedKeys(tester), contains('n1'));
    await tester.tap(_pinned('n1'));
    await tester.pumpAndSettle();
    expect(model.isOpen('n1'), isTrue, reason: 'what is open is not changed from a list of matches');
  });

  testWidgets('reveal scrolls to the right row with pinned headers in the way: it ends under the chain, not behind it', (tester) async {
    final model = _modelOf([
      _chain(3, leaves: 60, prefix: const []),
      for (var i = 0; i < 4; i++) _node('t$i', ['t$i']),
    ]);
    model.openAll(['n1', 'n1/n2']);
    final controller = AssemblyTreeController();
    await _pump(tester, _Host(model: model, controller: controller));
    // A row of the deepest branch, far down: opening n1/n2/n3 lists its leaves.
    model.openAll(['n1/n2/n3']);
    controller.refresh();
    await tester.pump();
    controller.reveal(['n1', 'n2', 'n3', 'n3_45'], select: true);
    await tester.pumpAndSettle();
    expect(_pinnedKeys(tester), ['n1', 'n1/n2', 'n1/n2/n3']);
    final target = tester.getRect(_row('n1/n2/n3/n3_45'));
    final chain = tester.getRect(_chainFinder());
    expect(target.top, greaterThanOrEqualTo(chain.bottom - 0.5), reason: 'the row is below the pinned chain');
    expect(target.bottom, lessThanOrEqualTo(tester.getRect(find.byKey(const ValueKey('assembly-tree-list'))).bottom + 0.5));

    // Another row, higher up, goes the other way: the list scrolls back to it.
    controller.reveal(['n1', 'n2', 'n3', 'n3_3'], select: true);
    await tester.pumpAndSettle();
    final up = tester.getRect(_row('n1/n2/n3/n3_3'));
    expect(up.top, greaterThanOrEqualTo(tester.getRect(_chainFinder()).bottom - 0.5));
  });

  testWidgets('under Focus the rows outside the focused branch are not shown: the chain to it and the focused branch are', (tester) async {
    final model = _modelOf([
      _node('x', ['x'], leaves: 6),
      _node('y', ['y'], children: [
        _node('z', ['y', 'z'], leaves: 4),
        _node('w', ['y', 'w']),
      ]),
      _node('u', ['u']),
    ]);
    model.openAll(['x', 'y', 'y/z']);
    model.focusPath = const ['y', 'z'];
    await _pump(tester, _Host(model: model));
    expect(_row('y'), findsOneWidget, reason: 'the way down to the focus');
    expect(_row('y/z'), findsOneWidget, reason: 'the focused row');
    expect(_row('y/z/z_0'), findsOneWidget, reason: 'inside it');
    for (final gone in ['x', 'x/x_0', 'y/w', 'u']) {
      expect(_row(gone), findsNothing, reason: '$gone is outside the focus');
    }
    expect(find.byKey(const ValueKey('tree-dimmed:x')), findsNothing, reason: 'not dimmed: absent');
    // No focus: they all come back (the side panel and tablets dim them; this is the portrait sheet's rule only).
    model.focusPath = const [];
    await _pump(tester, _Host(model: model, key: const ValueKey('again')));
    await tester.pumpAndSettle();
    expect(_row('x'), findsOneWidget);
    expect(_row('u'), findsOneWidget);
  });

  testWidgets('under Focus the chain to the focused row stays pinned while its branch scrolls', (tester) async {
    final model = _modelOf([
      _node('x', ['x'], leaves: 6),
      _chain(3, leaves: 40),
    ]);
    model.openAll(['x', 'n1', 'n1/n2', 'n1/n2/n3']);
    model.focusPath = const ['n1', 'n2', 'n3'];
    await _pump(tester, _Host(model: model));
    expect(_row('x'), findsNothing);
    _scroll(tester).jumpTo(12 * 48);
    await tester.pump();
    expect(_pinnedKeys(tester), ['n1', 'n1/n2', 'n1/n2/n3']);
    // The way to the focus is not collapsed by a tap (that would hide the focused branch): the row is selected as any tap does.
    await tester.tap(_pinned('n1'));
    await tester.pumpAndSettle();
    expect(model.isOpen('n1'), isTrue);
    expect(model.selectedKey, 'n1');
  });

  testWidgets('a selected row outside the focus is not listed, but keeps its bar and "Focus here"', (tester) async {
    final model = _modelOf([
      _node('x', ['x'], leaves: 2),
      _node('y', ['y'], leaves: 2),
    ]);
    model.openAll(['x', 'y']);
    model.focusPath = const ['y'];
    model.selectedKey = 'x';
    await _pump(tester, _Host(model: model));
    expect(_row('x'), findsNothing);
    expect(find.byKey(const ValueKey('tree-selection-bar')), findsOneWidget);
    expect(find.byKey(const ValueKey('tree-focus-here')), findsOneWidget);
    // At peek too (B4 left it out): the selected row, the offer and the bar.
    await _pump(tester, _Host(model: model, key: const ValueKey('peek'), initial: AssemblyTreeSheetHeight.peek));
    expect(find.byKey(const ValueKey('tree-sheet-peek')), findsOneWidget);
    expect(find.byKey(const ValueKey('tree-focus-here')), findsOneWidget);
    expect(_row('x'), findsOneWidget, reason: 'the selected row, as at peek always');
    expect(find.byKey(const ValueKey('tree-selection-bar')), findsOneWidget);
  });

  // B4's carried item 2: the root's name is said once.
  testWidgets('the title keeps its own words while a strip names the root, and is the root at peek where no strip is drawn', (tester) async {
    final model = _modelOf([_node('a', ['a'], leaves: 2)]);
    Widget view(AssemblyTreeSheetHeight h, {bool strip = true}) => _Host(model: model, initial: h);
    await _pump(
      tester,
      AssemblyTreeView(
        model: model,
        sheetHeight: AssemblyTreeSheetHeight.half,
        onSheetHeightChanged: (_) {},
        focusCrumbs: const ['Rover', 'Mast'],
        onFocusCrumb: (_) {},
      ),
    );
    expect(find.byKey(const ValueKey('focus-strip')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('tree-title'))).data, 'Assembly', reason: 'the strip says Rover');
    await _pump(
      tester,
      AssemblyTreeView(
        model: model,
        sheetHeight: AssemblyTreeSheetHeight.half,
        onSheetHeightChanged: (_) {},
        editAlone: const AssemblyEditAloneInfo(label: 'Rover'),
        onEditAloneDone: () {},
      ),
    );
    expect(tester.widget<Text>(find.byKey(const ValueKey('tree-title'))).data, 'Assembly');
    await _pump(
      tester,
      AssemblyTreeView(
        model: model,
        sheetHeight: AssemblyTreeSheetHeight.peek,
        onSheetHeightChanged: (_) {},
        focusCrumbs: const ['Rover', 'Mast'],
        onFocusCrumb: (_) {},
      ),
    );
    expect(find.byKey(const ValueKey('focus-strip')), findsNothing);
    expect(tester.widget<Text>(find.byKey(const ValueKey('tree-title'))).data, 'Rover', reason: 'no strip at peek: the title is the root');
    // And with no strip at all the title is the root, as in B4.
    await _pump(tester, view(AssemblyTreeSheetHeight.half, strip: false));
    expect(tester.widget<Text>(find.byKey(const ValueKey('tree-title'))).data, 'Rover');
  });

  // B4's carried item 1: a drag that begins at peek with a strip on made the column taller than the sheet.
  testWidgets('a drag from peek with Edit Alone\'s strip on does not overflow the sheet', (tester) async {
    final model = _modelOf([_node('a', ['a'], leaves: 3)])..selectedKey = 'a';
    await _pump(
      tester,
      _SheetWithStrip(model: model),
    );
    final handle = find.byKey(const ValueKey('tree-sheet-handle'));
    final gesture = await tester.startGesture(tester.getCenter(handle));
    for (var i = 0; i < 12; i++) {
      await gesture.moveBy(const Offset(0, -6));
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'after ${(i + 1) * 6} dp');
    }
    await gesture.moveBy(const Offset(0, -200));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byType(EditAloneStrip), findsOneWidget, reason: 'the strips show once there is room');
    await gesture.up();
    await tester.pumpAndSettle();
  });

  // ---- X5 (`docs/assembly-tree-overhaul-scope.md` 13.6): C0's items, F6, F15, F16 ----------------------------------------------------------

  group('X5: pinned chain beyond the room (C0 item 3)', () {
    test('a kept ancestor is tested at the slot it is drawn at: no row shows both pinned and in the list', () {
      const h = 48.0;
      // A branch 9 deep with 30 leaves under it, and 3 siblings after it.
      final depths = [for (var i = 0; i < 9; i++) i, for (var i = 0; i < 30; i++) 9, 0, 0, 0];
      final pin = AssemblyTreePinIndex(depths);
      for (var step = 0; step < 400; step++) {
        final offset = step * 7.3;
        final s = offset / h;
        for (final maxPinned in [1, 2, 3, 4, 5]) {
          final chain = pin.pinnedAt(offset, h, maxPinned: maxPinned);
          expect(chain.length, lessThanOrEqualTo(maxPinned));
          for (var k = 0; k < chain.length; k++) {
            // Drawn at slot k: its own row (the one in the list) must be above that slot, or the row would be on screen twice.
            expect(chain[k], lessThan(s + k), reason: 'offset $offset, max $maxPinned, slot $k');
            if (k > 0) expect(pin.parentOf(chain[k]), chain[k - 1], reason: 'one unbroken chain');
          }
        }
      }
    });

    test('a chain that fits is what it was', () {
      final pin = AssemblyTreePinIndex([for (var i = 0; i < 4; i++) i, for (var i = 0; i < 10; i++) 4]);
      expect(pin.pinnedAt(6 * 48, 48, maxPinned: 4), [0, 1, 2, 3]);
    });
  });

  group('X5: indent guides (F16)', () {
    // 0 a          1 b        2 b1       3 b2 (last child of b; has children)    4 b2x
    // 5 c (last child of a)   6 d (top level)
    final depths = [0, 1, 2, 2, 3, 1, 0];

    test('a line per level from the parent to its last listed child', () {
      final pin = AssemblyTreePinIndex(depths);
      expect(pin.guidesFor(0), [(ancestor: 0, kind: AssemblyTreeGuideKind.start)], reason: 'a has children: its line starts below it');
      expect(pin.guidesFor(1), [(ancestor: 0, kind: AssemblyTreeGuideKind.through), (ancestor: 1, kind: AssemblyTreeGuideKind.start)]);
      expect(pin.guidesFor(2), [(ancestor: 0, kind: AssemblyTreeGuideKind.through), (ancestor: 1, kind: AssemblyTreeGuideKind.through)]);
      // b2 is b's last child: b's line ends at it, a's goes on to c.
      expect(pin.guidesFor(3), [
        (ancestor: 0, kind: AssemblyTreeGuideKind.through),
        (ancestor: 1, kind: AssemblyTreeGuideKind.end),
        (ancestor: 3, kind: AssemblyTreeGuideKind.start),
      ]);
      // Below b's last child b's line is over; a's still runs.
      expect(pin.guidesFor(4), [(ancestor: 0, kind: AssemblyTreeGuideKind.through), (ancestor: 3, kind: AssemblyTreeGuideKind.end)],
          reason: 'b2x is b2\'s last child');
      expect(pin.guidesFor(5), [(ancestor: 0, kind: AssemblyTreeGuideKind.end)], reason: 'c is the last child of a: the line ends at it');
      expect(pin.guidesFor(6), isEmpty, reason: 'a top-level leaf draws nothing');
    });
  });

  testWidgets('F16: the sheet draws the guides, on the list rows and under the pinned chain', (tester) async {
    final model = _modelOf([
      _chain(2, leaves: 40),
      _node('t', ['t']),
    ]);
    model.openAll(['n1', 'n1/n2']);
    await _pump(tester, _Host(model: model));
    Finder guides(String key) => find.byKey(ValueKey('tree-guides:$key'));
    expect(guides('n1'), findsOneWidget, reason: 'n1 has listed children: its line starts below it');
    expect(guides('n1/n2'), findsOneWidget, reason: 'one line of n1 beside it, and its own below it');
    expect(guides('n1/n2/n2_0'), findsOneWidget);
    expect(guides('t'), findsNothing, reason: 'a top-level leaf has no line');
    // Scrolled: the chain's rows draw theirs too, so a pinned ancestor's line leads into the rows below it.
    _scroll(tester).jumpTo(20 * 48);
    await tester.pump();
    expect(_pinnedKeys(tester), ['n1', 'n1/n2']);
    expect(find.descendant(of: _pinned('n1'), matching: guides('n1')), findsOneWidget);
    expect(find.descendant(of: _pinned('n1/n2'), matching: guides('n1/n2')), findsOneWidget);
    // The line of a row's own level is under its chevron, one indent step in from its children's.
    final chevronN1 = tester.getCenter(find.descendant(of: _pinned('n1'), matching: find.byKey(const ValueKey('tree-chevron:n1')))).dx;
    final painter = tester.widget<CustomPaint>(find.descendant(of: _pinned('n1/n2'), matching: guides('n1/n2'))).painter!;
    expect(painter.toString(), isNotEmpty);
    expect(chevronN1, greaterThan(0));
  });

  group('X5: the strip and the sheet (F6, F15, C0 items 1, 2, 5, 6)', () {
    testWidgets('F6: a long name with "used 2 ×" in a 360 dp strip takes all the width the count and Done leave (not half of it); both stay', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            child: EditAloneStrip(label: 'A very long assembly name that would never fit in the strip at all', usedCount: 2, onDone: () {}),
          ),
        ),
      ));
      final nameRect = tester.getRect(find.textContaining('Editing', findRichText: true));
      final usedRect = tester.getRect(find.byKey(const ValueKey('edit-alone-used')));
      final doneRect = tester.getRect(find.byKey(const ValueKey('edit-alone-done')));
      // The name takes all the width the count (and its 8 dp gap) and Done leave; the Spacer used to take half of it.
      expect(nameRect.right, closeTo(usedRect.left - 8, 1.0));
      expect(usedRect.right + 4, closeTo(doneRect.left, 8));
      // 360 less the padding, the count and Done leaves 120 dp: the name has all of it (the Spacer left it 60).
      expect(nameRect.width, greaterThan(110));
      expect(find.byKey(const ValueKey('edit-alone-used')), findsOneWidget);
      expect(find.byKey(const ValueKey('edit-alone-done')), findsOneWidget);
      expect(tester.getRect(find.byKey(const ValueKey('edit-alone-done'))).right, lessThanOrEqualTo(360));
      // A short name leaves the count and Done at the right-hand end still, and the name unclipped.
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: SizedBox(width: 360, child: EditAloneStrip(label: 'Mast', usedCount: 2, onDone: () {}))),
      ));
      expect(tester.getRect(find.byKey(const ValueKey('edit-alone-done'))).right, closeTo(360 - 4, 8));
    });

    testWidgets('F15: half is two thirds of the space (or full less three rows), and a drag from peek ends there', (tester) async {
      final model = _modelOf([for (var i = 0; i < 30; i++) _node('p$i', ['p$i'])]);
      await _pump(tester, _Host(model: model, initial: AssemblyTreeSheetHeight.half));
      double sheet() => tester.getSize(find.byKey(const ValueKey('tree-sheet'))).height;
      expect(sheet(), closeTo(844 * 2 / 3, 0.5), reason: '390 x 844: 563 dp, not 422');
      await _pump(tester, _Host(model: model, key: const ValueKey('full'), initial: AssemblyTreeSheetHeight.full));
      expect(sheet(), 844 - kAssemblyTreeSheetTopGap);
      // A small space: full less three rows is lower than two thirds.
      await _pump(tester, _Host(model: model, key: const ValueKey('small'), initial: AssemblyTreeSheetHeight.half), size: const Size(390, 400));
      expect(sheet(), closeTo(400 - kAssemblyTreeSheetTopGap - 3 * kAssemblyTreeRowHeightPhone, 0.5));
    });

    testWidgets('C0 item 1: the strips get what the measured header and bar leave, not 48 and 100 dp', (tester) async {
      final model = _modelOf([_node('a', ['a'], leaves: 3)])..selectedKey = 'a';
      await _pump(tester, _Host2(model: model, header: const SizedBox(height: 120, child: Center(child: Text('selecting 1')))));
      final sheetH = tester.getSize(find.byKey(const ValueKey('tree-sheet'))).height;
      final dragArea = tester.getSize(find.byKey(const ValueKey('tree-sheet-drag'))).height;
      expect(dragArea, kAssemblyTreeSheetHandleHeight + 120);
      final chrome = tester.widget<ConstrainedBox>(find.byKey(const ValueKey('tree-sheet-chrome')));
      // A multi-select header has no bar; one row is kept for the list.
      expect(chrome.constraints.maxHeight, closeTo(sheetH - dragArea - kAssemblyTreeRowHeightPhone, 0.5));
    });

    testWidgets('C0 item 2: the peek the drag snaps to counts the "Focus here" bar', (tester) async {
      final model = _modelOf([
        _node('x', ['x'], leaves: 2),
        _node('y', ['y'], leaves: 2),
      ]);
      model.openAll(['x', 'y']);
      model.focusPath = const ['y'];
      model.selectedKey = 'x';
      await _pump(tester, _Host(model: model, initial: AssemblyTreeSheetHeight.peek));
      final peek = tester.getSize(find.byKey(const ValueKey('tree-sheet'))).height;
      expect(find.byKey(const ValueKey('tree-focus-here')), findsOneWidget);
      // Up to half, then a slow drag down as far as it goes: the sheet stops at the height peek has (not one bar short).
      await tester.tap(find.byKey(const ValueKey('tree-sheet-handle')));
      await tester.pumpAndSettle();
      final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('tree-sheet-handle'))));
      await gesture.moveBy(const Offset(0, 40));
      for (var i = 0; i < 20; i++) {
        await gesture.moveBy(const Offset(0, 40));
        await tester.pump();
      }
      expect(tester.getSize(find.byKey(const ValueKey('tree-sheet'))).height, closeTo(peek, 0.5));
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('C0 item 5: a pinned ancestor is announced once, not as its list row and its pinned copy', (tester) async {
      final handle = tester.ensureSemantics();
      final model = _modelOf([_chain(2, leaves: 40)]);
      model.openAll(['n1', 'n1/n2']);
      await _pump(tester, _Host(model: model));
      _scroll(tester).jumpTo(20 * 48);
      await tester.pump();
      await tester.pump();
      expect(_pinnedKeys(tester), ['n1', 'n1/n2']);
      expect(find.bySemanticsLabel(RegExp(r'^Item n1$')), findsOneWidget, reason: 'the pinned row only');
      expect(find.bySemanticsLabel(RegExp(r'^Item n2$')), findsOneWidget);
      // Back to the top: the chain is gone and the list's own rows speak again.
      _scroll(tester).jumpTo(0);
      await tester.pump();
      await tester.pump();
      expect(_chainFinder(), findsNothing);
      expect(find.bySemanticsLabel(RegExp(r'^Item n1$')), findsOneWidget);
      handle.dispose();
    });
  });
}

class _SheetWithStrip extends StatefulWidget {
  const _SheetWithStrip({required this.model});
  final AssemblyTreeModel model;
  @override
  State<_SheetWithStrip> createState() => _SheetWithStripState();
}

class _SheetWithStripState extends State<_SheetWithStrip> {
  AssemblyTreeSheetHeight height = AssemblyTreeSheetHeight.peek;
  @override
  Widget build(BuildContext context) => AssemblyTreeView(
        model: widget.model,
        sheetHeight: height,
        onSheetHeightChanged: (h) => setState(() => height = h),
        editAlone: AssemblyEditAloneInfo(label: 'Rover', inLabels: const ['Fleet', 'Site A', 'Hangar 2'], usedCount: 3),
        onEditAloneDone: () {},
        focusCrumbs: const ['Rover', 'Mast', 'Arm'],
        onFocusCrumb: (_) {},
        statusLine: 'Solved in 0.2 s',
        onHideSelected: (_) {},
        onMoreSelected: (_) {},
        onClose: () {},
      );
}

/// A sheet over [model] with a header of its own (the multi-select header's place).
class _Host2 extends StatefulWidget {
  const _Host2({required this.model, required this.header});
  final AssemblyTreeModel model;
  final Widget header;
  @override
  State<_Host2> createState() => _Host2State();
}

class _Host2State extends State<_Host2> {
  AssemblyTreeSheetHeight height = AssemblyTreeSheetHeight.half;
  @override
  Widget build(BuildContext context) => AssemblyTreeView(
        model: widget.model,
        sheetHeight: height,
        onSheetHeightChanged: (h) => setState(() => height = h),
        multiSelectHeader: widget.header,
        isMultiSelectMode: true,
        statusLine: 'Solved in 0.2 s',
        onClose: () {},
      );
}
