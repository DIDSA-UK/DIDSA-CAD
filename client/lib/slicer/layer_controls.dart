/// What is round the layers while they are looked at: the slider down the side, the legend and what had to be left out.
library;

import 'package:material_ui/material_ui.dart';

import 'gcode_layers.dart';
import 'layer_view.dart';
import 'slicer_format.dart' show formatNumber;

/// The slider down the side, with a button for one layer up and one for one down. The top is the last layer.
class LayerSlider extends StatelessWidget {
  const LayerSlider({super.key, required this.view});

  final LayerView view;

  @override
  Widget build(BuildContext context) {
    final data = view.data!;
    final layer = view.layer, last = data.layers - 1;
    Widget button(String key, String label, IconData icon, int by) => IconButton.filledTonal(
          key: ValueKey(key),
          tooltip: label,
          onPressed: (by > 0 ? layer < last : layer > 0) ? () => view.step(by) : null,
          icon: Icon(icon),
        );
    final words = '${layer + 1} of ${data.layers}';
    final height = '${formatNumber(data.z[layer])} mm';
    // A short screen has no room for the words and the slider both: the buttons and the slider matter more.
    return LayoutBuilder(
      builder: (context, box) {
        final short = box.maxHeight < 200;
        return Column(
          children: [
            if (!short)
              Container(
                key: const ValueKey('layer-number'),
                width: 64,
                padding: const EdgeInsets.symmetric(vertical: 4),
                margin: const EdgeInsets.only(bottom: 4),
                decoration: BoxDecoration(color: Theme.of(context).colorScheme.surfaceContainerHigh, borderRadius: BorderRadius.circular(8)),
                child: Semantics(
                  label: 'Layer $words, $height',
                  excludeSemantics: true,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('$words\n$height', textAlign: TextAlign.center, style: const TextStyle(fontSize: 11)),
                  ),
                ),
              ),
            button('layer-up', 'One layer up', Icons.keyboard_arrow_up, 1),
            Expanded(
              child: RotatedBox(
                quarterTurns: 3,
                child: Slider(
                  key: const ValueKey('layer-slider'),
                  value: layer.toDouble(),
                  max: last == 0 ? 1 : last.toDouble(),
                  onChanged: last == 0 ? null : (value) => view.show(value.round()),
                  semanticFormatterCallback: (value) => 'Layer ${value.round() + 1} of ${data.layers}',
                ),
              ),
            ),
            button('layer-down', 'One layer down', Icons.keyboard_arrow_down, -1),
          ],
        );
      },
    );
  }
}

/// What each colour is, only for the kinds this file has, with travel moves to be switched on.
class LayerLegend extends StatelessWidget {
  const LayerLegend({super.key, required this.view});

  final LayerView view;

  @override
  Widget build(BuildContext context) {
    final data = view.data!;
    const words = TextStyle(color: Color(0xFFE5EAEF), fontSize: 12);
    Widget entry(LineKind kind) => Row(
          key: ValueKey('legend-${kind.name}'),
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(width: 14, height: 4, color: kLineColors[kind]!.withValues(alpha: 1)),
            const SizedBox(width: 5),
            Flexible(child: Text(kind == LineKind.outerWall && view.wallsAlike ? 'Walls' : kind.label, style: words)),
          ],
        );
    final notes = [
      if (data.thinned) 'A very big file: fine detail is left out of this picture. The file itself is whole.',
      if (data.unreadable > 0)
        data.unreadable == 1 ? "1 line of the file couldn't be read, so something may be missing here." : "${data.unreadable} lines of the file couldn't be read, so something may be missing here.",
    ];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(color: const Color(0xC81B2128), borderRadius: BorderRadius.circular(8)),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Wrap(
              spacing: 12,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final kind in view.kinds) entry(kind),
                InkWell(
                  key: const ValueKey('travel'),
                  onTap: () => view.showTravel(!view.travel),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox.square(
                        dimension: 32,
                        child: Checkbox(value: view.travel, onChanged: (on) => view.showTravel(on!), side: const BorderSide(color: Color(0xFFE5EAEF), width: 2)),
                      ),
                      Flexible(child: Text(LineKind.travel.label, style: words)),
                    ],
                  ),
                ),
              ],
            ),
            for (final (i, note) in notes.indexed) Padding(padding: const EdgeInsets.only(top: 4), child: Text(note, key: ValueKey('layer-note-$i'), style: words)),
          ],
        ),
      ),
    );
  }
}
