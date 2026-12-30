import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../viewport3d/resizable_tool_panel.dart';
import 'sketch_controller.dart';
import '../viewport3d/keyboard_shortcuts.dart';

/// 3D-viewport Text tool round (`docs/text-tool-3d-viewport-scope.md`
/// §2.3): the Text tool's own configuring bar, replacing the old "Edit
/// Text" `AlertDialog` (`sketch_ribbon.dart`'s former
/// `_SetTextPropertiesDialog`) - built on the same shared
/// [ResizableToolPanel] shell `sketch_pattern_bar.dart`'s [PatternValueBar]
/// uses (per the task's own "use the pattern tool bar as a reference"
/// instruction), so it's draggable/scrollable the same way, rather than a
/// fixed-size modal. Shown whenever [SketchController.textBarTextId] is
/// non-null (set by the ribbon's "Edit Text" action;
/// [SketchController.closeTextBar] clears it) - unlike [PatternValueBar]
/// this isn't tied to a dedicated [SketchMode], since Text editing happens
/// entirely within ordinary Select mode.
///
/// Every field applies on submit (Enter), when a font is picked, and on
/// Done - each time everything typed so far, in one [SketchController.
/// setTextProperties] PATCH. A phone's keyboard makes it easy to go from one
/// field to the next, or to Done, without submitting. Esc closes the panel
/// and leaves out what was not yet applied.
///
/// The Text can also change behind the panel (the resize handle sets the
/// same `size` as the height field; undo). A field the user has not touched
/// follows it, and is never sent.
class TextValueBar extends StatelessWidget {
  final SketchController controller;

  const TextValueBar({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final textId = controller.textBarTextId;
        if (textId == null) return const SizedBox.shrink();
        final text = controller.texts[textId];
        // The Text this bar was opened for got deleted (undo of its own
        // creation, or an external change) while the bar was still open -
        // closes itself rather than showing stale/empty fields.
        if (text == null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            controller.closeTextBar();
          });
          return const SizedBox.shrink();
        }
        // Fresh State per Text id, mirroring `sketch_pattern_bar.dart`'s
        // own re-seeding key - switching to editing a *different* Text
        // (in principle, via a fresh ribbon tap while this is open) must
        // reset every field's starting value, not carry the previous
        // Text's own text-editing-controller content over.
        return _TextValueBarContent(key: ValueKey(textId), controller: controller, textId: textId);
      },
    );
  }
}

class _TextValueBarContent extends StatefulWidget {
  final SketchController controller;
  final String textId;

  const _TextValueBarContent({super.key, required this.controller, required this.textId});

  @override
  State<_TextValueBarContent> createState() => _TextValueBarContentState();
}

class _TextValueBarContentState extends State<_TextValueBarContent> {
  late final TextEditingController _contentText;
  late final TextEditingController _heightText;
  late final TextEditingController _rotationText;
  late String _font;
  bool _fontExpanded = false;
  String? _heightError;
  String? _rotationError;

  /// The Text as the fields last took it over: one that still says this has not been touched.
  late SketchTextView _shown;

  @override
  void initState() {
    super.initState();
    _shown = widget.controller.texts[widget.textId]!;
    _contentText = TextEditingController(text: _shown.content);
    _heightText = TextEditingController(text: _shown.size.toString());
    _rotationText = TextEditingController(text: _shown.rotationDegrees.toString());
    _font = _shown.font;
  }

  /// Runs on every change of the controller (see [TextValueBar.build]).
  @override
  void didUpdateWidget(_TextValueBarContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    final text = widget.controller.texts[widget.textId]!;
    if (_contentText.text == _shown.content && _shown.content != text.content) _contentText.text = text.content;
    // By value: "20" as typed is the 20.0 that was then saved.
    void follow(TextEditingController field, double was, double now) {
      if (was != now && double.tryParse(field.text) == was) field.text = now.toString();
    }

    follow(_heightText, _shown.size, text.size);
    follow(_rotationText, _shown.rotationDegrees, text.rotationDegrees);
    if (_font == _shown.font) _font = text.font;
    _shown = text;
  }

  @override
  void dispose() {
    _contentText.dispose();
    _heightText.dispose();
    _rotationText.dispose();
    super.dispose();
  }

  /// Applies every field the user has changed, all in one edit. False (and nothing sent) if a number cannot be read.
  /// Emptied content is left out: a Text always has some.
  bool _apply() {
    final size = double.tryParse(_heightText.text);
    final rotation = double.tryParse(_rotationText.text);
    final sizeOk = size != null && size.isFinite && size > 0;
    final rotationOk = rotation != null && rotation.isFinite;
    setState(() {
      _heightError = sizeOk ? null : 'Enter a positive number';
      _rotationError = rotationOk ? null : 'Enter a number';
    });
    if (!sizeOk || !rotationOk) return false;
    unawaited(widget.controller.setTextProperties(
      widget.textId,
      content: _contentText.text.isEmpty || _contentText.text == _shown.content ? null : _contentText.text,
      font: _font == _shown.font ? null : _font,
      size: size == _shown.size ? null : size,
      rotationDegrees: rotation == _shown.rotationDegrees ? null : rotation,
    ));
    return true;
  }

  void _selectFont(String font) {
    setState(() {
      _font = font;
      _fontExpanded = false;
    });
    _apply();
  }

  void _done() {
    if (_apply()) _close();
  }

  void _close() {
    // Same deferral every other bar's own close/confirm action here uses
    // (see `sketch_pattern_bar.dart`'s `_confirm`/`_cancel`) - avoids
    // tearing down this widget (and its still-focused TextFields) from
    // inside the very callback one of them triggered.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.controller.closeTextBar();
    });
  }

  @override
  Widget build(BuildContext context) {
    return ResizableToolPanel(
      title: 'Text',
      dragHandleKey: const Key('textValueBarDragHandle'),
      resizableAreaKey: const Key('textValueBarResizableArea'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const Key('textValueBarContentField'),
            controller: _contentText,
            decoration: const InputDecoration(labelText: 'Text', border: OutlineInputBorder()),
            onEditingComplete: _apply,
          ),
          const SizedBox(height: 12),
          _fontPicker(),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('textValueBarHeightField'),
                  controller: _heightText,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(
                    labelText: 'Height',
                    suffixText: 'mm',
                    errorText: _heightError,
                    border: const OutlineInputBorder(),
                  ),
                  onEditingComplete: _apply,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  key: const Key('textValueBarRotationField'),
                  controller: _rotationText,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                  decoration: InputDecoration(
                    labelText: 'Rotation',
                    suffixText: '°',
                    errorText: _rotationError,
                    border: const OutlineInputBorder(),
                  ),
                  onEditingComplete: _apply,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              ToolPanelKeys(onConfirm: _done, onCancel: _close),
              FilledButton(onPressed: _done, child: const Text('Done')),
            ],
          ),
        ],
      ),
    );
  }

  /// Collapsed: a single tappable row naming the current font, rendered in
  /// its own face (the task's own ask: "select font can expand to show
  /// font names displayed in the font"). Expanded: every allowlisted font
  /// as its own row, each likewise rendered in its own face, so picking
  /// one is a genuine visual preview rather than a plain text dropdown -
  /// tapping any row (including the current one, to collapse without
  /// changing it) closes the list back down.
  Widget _fontPicker() {
    // A single tap target per row (the collapsed tile and every expanded
    // row alike) - deliberately *not* nesting one `InkWell` (row tap)
    // inside another (the collapsed tile's own expand tap), which
    // silently made both taps ambiguous (Flutter's gesture arena let the
    // inner one win every time, so tapping the collapsed tile actually
    // re-selected the *current* font - a no-op - instead of expanding;
    // caught by `sketch_text_bar_test.dart`'s own expand test before this
    // ever shipped). Plain content + an explicit `onTap` param instead.
    Widget fontTile(String font, {required bool selected, required bool showChevron, required VoidCallback onTap, Key? key}) =>
        InkWell(
          key: key,
          onTap: onTap,
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              border: Border.all(
                color: selected ? Theme.of(context).colorScheme.primary : Theme.of(context).dividerColor,
              ),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Row(
              children: [
                Expanded(child: Text(font, style: TextStyle(fontFamily: font, fontSize: 18))),
                if (showChevron) Icon(_fontExpanded ? Icons.expand_less : Icons.expand_more, size: 20),
              ],
            ),
          ),
        );

    if (!_fontExpanded) {
      return fontTile(
        _font,
        selected: true,
        showChevron: true,
        key: const Key('textValueBarFontCollapsed'),
        onTap: () => setState(() => _fontExpanded = true),
      );
    }
    return Column(
      key: const Key('textValueBarFontExpanded'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final font in textFontOptions)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: fontTile(font, selected: font == _font, showChevron: false, onTap: () => _selectFont(font)),
          ),
      ],
    );
  }
}
