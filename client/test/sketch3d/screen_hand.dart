import 'dart:convert';

import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/sketch/sketch_screen.dart' show SketchReferenceSource;
import 'package:didsa_cad_client/sketch3d/drawing.dart';
import 'package:didsa_cad_client/sketch3d/part_shapes.dart' show PartPlane;
import 'package:didsa_cad_client/sketch3d/sketch_3d_screen.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_session.dart';
import 'package:didsa_cad_client/viewport3d/part_viewport.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_scene/scene.dart' show Scene;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math_64.dart';

const Size phoneSize = Size(390, 780);
const Size deskSize = Size(1280, 800);

/// For `setUpAll`. The answer is kept for the whole test file, so it must not come on the clock of its first test.
Future<void> findThereIsNoGpu() => Scene.initializeStaticResources().then((_) {}, onError: (_) {});

/// A user at the real [Sketch3DScreen]: real fingers, mouse and keys on the real viewport, which has no 3D scene in a test.
class ScreenHand {
  ScreenHand(this.tester);

  final WidgetTester tester;

  /// What a user has done with a finger: every swipe, tap, digit and button is one.
  int actions = 0;

  /// Time for what does not follow the test's clock: a real server, and the viewport finding out that there is no GPU.
  Future<void> really() async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 1));
  }

  Sketch3DScreenState get screen => tester.state(find.byType(Sketch3DScreen));
  Sketch3DSession get session => screen.session;
  Drawing get drawing => session.drawing;

  /// How the screen was left.
  Sketch3DLeft? left;

  Future<void> open(Sketch3DApi api, String partId, Sketch3DAnswer opened, {Size size = phoneSize, String Function()? newId, bool snap = true, bool infer = true, bool? desktop, SketchReferenceSource? source, List<PartPlane> Function()? planes, Widget Function(BuildContext, VoidCallback)? tree, String? csv}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    left = null;
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      builder: (_, child) => LayoutModeScope(
        controller: LayoutModeController(preference: desktop ?? size == deskSize ? LayoutPreference.desktop : LayoutPreference.phone),
        child: child!,
      ),
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async => left = await Navigator.of(context).push(MaterialPageRoute<Sketch3DLeft>(
              builder: (_) => Sketch3DScreen(
                  api: api, partId: partId, opened: opened, newId: newId, pickCsv: () async => csv == null ? null : utf8.encode(csv), snap: snap, infer: infer, source: source, planes: planes, featureTreeBuilder: tree))),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await ready();
  }

  /// The screen is open and its view is there.
  Future<void> ready() async {
    await settle();
    for (var i = 0; i < 1000 && session.view == null; i++) {
      await really();
    }
    await settle();
  }

  /// The view has stopped moving.
  Future<void> settle() async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// The server has answered everything.
  Future<void> answered() async {
    for (var i = 0; i < 400 && !session.isSettled; i++) {
      await really();
    }
    expect(session.isSettled, isTrue, reason: 'the server never answered');
    await settle();
  }

  /// The screen has gone.
  Future<void> isLeft() async {
    for (var i = 0; i < 400 && left == null; i++) {
      await really();
    }
    await tester.pumpAndSettle();
  }

  Offset get _corner => tester.getTopLeft(find.byType(PartViewport));
  Offset at(Vector3 p) {
    final s = session.view!.toScreen(p)!;
    return _corner + Offset(s.x, s.y);
  }

  Offset get cursor => _corner + Offset(session.pointer!.at.x, session.pointer!.at.y);

  /// A finger from the middle of the view that moves until the cursor is at [p], as a user watching it does.
  Future<void> swipeTo(Vector3 p, {int bites = 4}) async {
    actions++;
    final finger = await tester.startGesture(tester.getCenter(find.byType(PartViewport)));
    for (var i = bites; i > 0; i--) {
      // The cursor goes slower than the finger.
      await finger.moveBy((at(p) - cursor) / 0.6 / i.toDouble());
      await tester.pump(const Duration(milliseconds: 16));
    }
    await finger.up();
    await tester.pump();
  }

  /// A swipe by [pixels] of the cursor the way [direction] looks.
  Future<void> towards(Vector3 direction, [double pixels = 60]) async {
    actions++;
    final from = drawing.cursorPlace, way = at(from + direction.normalized() * 100) - at(from);
    final finger = await tester.startGesture(tester.getCenter(find.byType(PartViewport)));
    for (var i = 0; i < 4; i++) {
      await finger.moveBy(way / way.distance * pixels / 0.6 / 4);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await finger.up();
    await tester.pump();
  }

  /// A tap anywhere in the view.
  Future<void> tap() async {
    actions++;
    await tester.tapAt(tester.getCenter(find.byType(PartViewport)) + const Offset(20, 60));
    await settle();
  }

  /// A finger that taps right on [p].
  Future<void> tapOn(Vector3 p) async {
    actions++;
    await tester.tapAt(at(p));
    await settle();
  }

  /// A finger or, with [mouse], a pressed button from one place to the other.
  Future<void> pull(Offset from, Offset to, {bool mouse = false, void Function()? halfway}) async {
    final TestGesture g;
    if (mouse) {
      await _movesTo(from);
      g = _mouse!;
      await g.down(from);
    } else {
      g = await tester.startGesture(from);
    }
    for (var i = 0; i < 8; i++) {
      await g.moveBy((to - from) / 8);
      await tester.pump(const Duration(milliseconds: 16));
      if (i == 6) halfway?.call();
    }
    await g.up();
    await settle();
  }

  bool shows(String key) => find.byKey(ValueKey('sketch3d-$key')).evaluate().isNotEmpty;

  /// The rows of the bar of what is selected: what there is, and what can be added. Both go on to the right.
  Finder get _rows => find.descendant(of: find.byKey(const ValueKey('sketch3d-selection-bar')), matching: find.byType(Scrollable));

  /// The words on every button of the bar whose key starts so.
  Future<List<String>> words(String keys) async {
    final all = <String, String>{};
    for (var row = 0; row < _rows.evaluate().length; row++) {
      final position = tester.state<ScrollableState>(_rows.at(row)).position;
      for (var at = 0.0;; at += 100) {
        position.jumpTo(at.clamp(0, position.maxScrollExtent));
        await tester.pump();
        for (final e in find.byWidgetPredicate((w) => switch (w.key) { ValueKey(value: final String v) => v.startsWith('sketch3d-$keys'), _ => false }).evaluate()) {
          all[(e.widget.key! as ValueKey<String>).value] = (find.descendant(of: find.byWidget(e.widget), matching: find.byType(Text)).evaluate().first.widget as Text).data!;
        }
        if (at >= position.maxScrollExtent) break;
      }
      position.jumpTo(0);
      await tester.pump();
    }
    return [...all.values];
  }

  /// The button with these words in the bar of what is selected.
  Future<void> choose(String words) async {
    final it = find.descendant(of: find.byKey(const ValueKey('sketch3d-selection-bar')), matching: find.text(words));
    for (var row = 0; row < _rows.evaluate().length && it.evaluate().isEmpty; row++) {
      final position = tester.state<ScrollableState>(_rows.at(row)).position;
      for (var at = 0.0; it.evaluate().isEmpty && at <= position.maxScrollExtent + 100; at += 100) {
        position.jumpTo(at.clamp(0, position.maxScrollExtent));
        await tester.pump();
      }
    }
    await tester.ensureVisible(it.first);
    await tester.pump();
    await tester.tap(it.first);
    await settle();
  }

  /// Holding Ctrl.
  Future<void> control(LogicalKeyboardKey key) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await strike(key);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  }

  /// With the number keys.
  Future<void> typeKeys(String digits) async {
    for (final k in digits.split('')) {
      final key = k == '.' ? LogicalKeyboardKey.period : LogicalKeyboardKey(LogicalKeyboardKey.digit0.keyId + int.parse(k));
      await strike(key, character: k);
    }
  }

  Future<void> press(String key) async {
    actions++;
    if (key == 'cancel' || key == 'csv') {
      // It is in the menu at the end of the bar.
      await tester.tap(find.byKey(const ValueKey('sketch3d-menu')));
      await settle();
    }
    final button = find.byKey(ValueKey('sketch3d-$key'));
    await tester.tap(button.evaluate().isEmpty && _onRibbon.containsKey(key) ? find.byKey(ValueKey('ribbon-${_onRibbon[key]}')) : button);
    await settle();
  }

  /// Where the desktop has the round buttons and the modes.
  static const Map<String, String> _onRibbon = {
    'mode-draw': 'Draw',
    'mode-select': 'Select',
    'mode-turn': 'Turn',
    'snap': 'Snap',
    'infer': 'Infer',
    'construction': 'Construct',
    'delete': 'Delete',
    'fit': 'Zoom to fit',
    'part': 'Part',
    'tree': 'Tree',
    'tool-pull': 'Pull',
    'tool-mirror': 'Mirror',
    'tool-box': 'Box frame',
    'tool-split': 'Split',
    'tool-bend': 'Bend',
  };

  /// On the pad.
  Future<void> type(String digits) async {
    for (final k in digits.split('')) {
      actions++;
      await tester.tap(find.byKey(ValueKey('sketch3d-key-$k')));
      await tester.pump();
    }
    await settle();
  }

  TestGesture? _mouse;

  Future<void> mouseTo(Vector3 p) => _movesTo(at(p));

  Future<void> _movesTo(Offset place) async {
    final mouse = _mouse ??= await () async {
      final m = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await m.addPointer(location: _corner + const Offset(30, 100));
      return m;
    }();
    await mouse.moveTo(place + const Offset(9, -9));
    await mouse.moveTo(place);
    await tester.pump();
  }

  Future<void> click() async {
    final where = cursor;
    await _mouse!.down(where);
    await _mouse!.up();
    await settle();
  }

  Future<void> strike(LogicalKeyboardKey key, {String? character}) async {
    await tester.sendKeyEvent(key, character: character);
    await settle();
  }

  String _text(String key) {
    final found = find.byKey(ValueKey('sketch3d-$key'));
    return found.evaluate().isEmpty ? '' : (tester.widget(found) as Text).data!;
  }

  String get says => _text('says');
  String get keeps => _text('keeps');
}
