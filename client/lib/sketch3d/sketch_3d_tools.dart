part of 'sketch_3d_screen.dart';

/// The buttons and number boxes of Pull, Mirror, Box frame, Split and Bend. What they do is in [Drawing].
extension _Tools on Sketch3DScreenState {
  static const Map<DrawTool, (String, CadShortcut, String)> _tools = {
    DrawTool.pull: ('assets/icons/feature/feature_pattern.svg', CadShortcut.sketch3DPull, 'Copy the selected lines along an axis'),
    DrawTool.mirror: ('assets/icons/feature/feature_mirror.svg', CadShortcut.sketch3DMirror, 'Copy the selected lines to the other side of a point'),
    DrawTool.box: ('assets/icons/feature/feature_boss.svg', CadShortcut.sketch3DBox, 'A box frame from the start point, before a line is drawn from it'),
    DrawTool.split: ('assets/icons/feature/feature_split.svg', CadShortcut.sketch3DSplit, 'Evenly spaced points on one selected line'),
    DrawTool.bend: ('assets/icons/feature/feature_fillet.svg', CadShortcut.sketch3DBend, 'Round the corner at a selected point where two lines meet'),
  };

  Drawing get _drawing => session.drawing;

  /// Pull, Mirror and the others are open.
  bool get _inTool => session.tool != DrawTool.draw;

  Map<CadShortcut, VoidCallback?> _toolShortcuts() =>
      {for (final MapEntry(key: tool, value: (_, key, _)) in _tools.entries) key: session.canStart(tool) ? () => session.startTool(tool) : null};

  List<RibbonCommand> _toolCommands() => [
        for (final MapEntry(key: tool, value: (svg, key, tooltip)) in _tools.entries)
          RibbonCommand(
              label: tool.words,
              svg: svg,
              tooltip: tooltip,
              shortcut: kCadShortcuts[key]!.keys,
              selected: session.tool == tool,
              onPressed: session.tool == tool || session.canStart(tool) ? () => session.startTool(tool) : null),
      ];

  /// Over the view while drawing: the tools that fit, or what else there is to choose for the one that is open.
  List<Widget> _toolKeys() {
    Widget choice(String words, String key, bool on, void Function(Drawing d) how) =>
        _Key(words, key: ValueKey('sketch3d-$key'), on: on, onTap: () => session.set(how));
    return switch (session.tool) {
      DrawTool.draw => [
          for (final tool in _tools.keys)
            if (session.canStart(tool)) _Key(tool.words, key: ValueKey('sketch3d-tool-${tool.name}'), onTap: () => session.startTool(tool)),
        ],
      DrawTool.pull => [choice('Join corners', 'join', _drawing.join, (d) => d.toggleJoin())],
      DrawTool.box => [choice('Bottom lines', 'feet', _drawing.feet, (d) => d.toggleFeet())],
      DrawTool.bend when _drawing.bendThere != null => [_Key('Take the bend off', key: const ValueKey('sketch3d-unbend'), onTap: session.unbend)],
      _ => const [],
    };
  }

  /// In the row of the axes: which way a box frame goes.
  Widget _boxWays(bool active) => _KeyRow([
        for (var k = 0; k < 3; k++)
          _Key('${axisNames[k]} ${_drawing.boxSigns[k] > 0 ? '+' : '−'}',
              key: ValueKey('sketch3d-flip-${axisNames[k]}'), color: axisColors[k], onTap: active ? () => session.set((d) => d.flipBox(k)) : null),
      ]);

  /// The numbers of the tool.
  Widget _toolBoxes() {
    final next = session.look.proposal;
    Widget box(int i, String name, String typed, {String seen = '', String unit = ''}) => Expanded(
          child: _Box(
            key: ValueKey('sketch3d-box-$i'),
            name: name,
            typed: typed,
            seen: seen,
            unit: unit,
            on: _drawing.fields > 1 && _drawing.field == i,
            onTap: _drawing.fields > 1 ? () => session.set((d) => d.setField(i)) : null,
          ),
        );
    final digits = _drawing.digits;
    return SizedBox(
      height: 48,
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        ...switch (session.tool) {
          DrawTool.pull => [
              box(0, 'Apart', digits[0], seen: next is Proposal ? plainNumber(next.length) : '', unit: 'mm'),
              box(1, 'Copies', '${_drawing.copies}'),
            ],
          DrawTool.mirror => [box(0, 'Mirror along', '', seen: next is MirrorProposal ? axisNames[next.axis] : '')],
          DrawTool.box => [for (final (i, name) in Drawing.boxNames.indexed) box(i, name, digits[i])],
          DrawTool.split => [box(0, 'Bays', digits[0]), box(1, 'At most', digits[1], unit: 'mm')],
          _ => [box(0, 'Radius', digits[0], seen: switch (_drawing.bendThere) { final r? => plainNumber(r, 2), _ => '' }, unit: 'mm')],
        },
      ]),
    );
  }

  /// In place of Done, Walk and Line.
  Widget _toolEnd() {
    final active = session.mode == Sketch3DMode.draw, next = session.tool == DrawTool.box && !_drawing.isTyped;
    return Row(children: [
      Expanded(flex: 4, child: _Key('Cancel', key: const ValueKey('sketch3d-tool-cancel'), big: true, onTap: active ? session.finishRun : null)),
      Expanded(
          flex: 3,
          child: _Key(next ? 'Next' : session.tool.words, key: const ValueKey('sketch3d-tool-do'), big: true, on: active, onTap: active ? session.tap : null)),
    ]);
  }
}
