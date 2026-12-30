import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../api/sketch_api_client.dart';
import '../viewport3d/resizable_tool_panel.dart';
import 'sketch_controller.dart';
import '../viewport3d/keyboard_shortcuts.dart';

/// The Text tool's panel, built on the shared [ResizableToolPanel] shell. Shown whenever [SketchController.textBarTextId] is
/// non-null (set by placing a Text and by the ribbon's "Edit Text"); Text editing happens in ordinary Select mode.
///
/// What is changed here is drawn as it would be ([SketchController.previewTextDraft]) and saved by Done, all as one edit. Cancel
/// and Esc close the panel and leave the Text as it was saved.
///
/// The Text can also change behind the panel (the resize handle, undo). A field whose saved value changes that way takes the new
/// value, so Done never puts the old one back.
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
        // The Text this bar was opened for got deleted (undo of its own creation, or an external change) while the bar was still
        // open - closes itself rather than showing stale/empty fields.
        if (text == null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            controller.closeTextBar();
          });
          return const SizedBox.shrink();
        }
        // Fresh State per Text id: editing a different Text must not carry over the previous one's fields.
        return _TextValueBarContent(key: ValueKey(textId), controller: controller, textId: textId);
      },
    );
  }
}

/// The signs a phone's keyboard has no key for, or hides.
const List<String> _symbols = ['⌀', '°', '±', '×', 'µ', 'Ω', '²'];

/// The server's limit on a Text's characters.
const int _maxContentLength = 500;

/// Control characters but the line break, which the server refuses (a pasted tab, say).
final RegExp _refusedCharacters = RegExp('[\u0000-\u0009\u000B-\u001F\u007F-\u009F\u2028\u2029]');

/// A number field: its controller, the values the server takes, and what to say about any other.
class _Number {
  final double min;
  final double max;
  final String problem;
  final TextEditingController text = TextEditingController();
  String? error;

  _Number(this.min, this.max, this.problem);

  double? get value {
    final number = double.tryParse(text.text);
    return number != null && number.isFinite && number >= min && number <= max ? number : null;
  }

  /// Takes a value changed behind the panel. Text that already says it (such as "20" for 20.0) is left as typed.
  void take(double number) {
    if (value != number) text.text = number.toString();
    error = null;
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
  final TextEditingController _contentText = TextEditingController();
  final _Number _size = _Number(0.001, 100000, 'From 0.001 to 100000');
  final _Number _rotation = _Number(-double.maxFinite, double.maxFinite, 'Enter a number');
  final _Number _letterSpacing = _Number(-50, 500, 'From -50 to 500');
  final _Number _lineSpacing = _Number(0.5, 5, 'From 0.5 to 5');

  /// The fields that are not typed.
  late String _font;
  late bool _bold;
  late bool _italic;
  late String _align;
  late String _verticalAlign;
  late bool _mirrored;
  late List<String> _path;
  late bool _pathReversed;
  late bool _pathSpread;

  bool _fontExpanded = false;
  bool _moreExpanded = false;
  bool _saving = false;

  /// The saved fields as the panel last took them over: what Done's changes are counted from.
  late TextFields _shown;

  @override
  void initState() {
    super.initState();
    _shown = widget.controller.texts[widget.textId]!.fields;
    _contentText.text = _shown.content;
    _size.take(_shown.size);
    _rotation.take(_shown.rotationDegrees);
    _letterSpacing.take(_shown.letterSpacing);
    _lineSpacing.take(_shown.lineSpacing);
    _font = _shown.font;
    _bold = _shown.bold;
    _italic = _shown.italic;
    _align = _shown.align;
    _verticalAlign = _shown.verticalAlign;
    _mirrored = _shown.mirrored;
    _path = _shown.pathEntityIds;
    _pathReversed = _shown.pathReversed;
    _pathSpread = _shown.pathSpread;
    unawaited(widget.controller.loadTextFonts());
  }

  /// Runs on every change of the controller (see [TextValueBar.build]).
  @override
  void didUpdateWidget(_TextValueBarContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    final saved = widget.controller.texts[widget.textId]!.fields;
    if (saved == _shown) return;
    if (saved.content != _shown.content && _contentText.text != saved.content) _contentText.text = saved.content;
    if (saved.size != _shown.size) _size.take(saved.size);
    if (saved.rotationDegrees != _shown.rotationDegrees) _rotation.take(saved.rotationDegrees);
    if (saved.letterSpacing != _shown.letterSpacing) _letterSpacing.take(saved.letterSpacing);
    if (saved.lineSpacing != _shown.lineSpacing) _lineSpacing.take(saved.lineSpacing);
    if (saved.font != _shown.font) _font = saved.font;
    if (saved.bold != _shown.bold) _bold = saved.bold;
    if (saved.italic != _shown.italic) _italic = saved.italic;
    if (saved.align != _shown.align) _align = saved.align;
    if (saved.verticalAlign != _shown.verticalAlign) _verticalAlign = saved.verticalAlign;
    if (saved.mirrored != _shown.mirrored) _mirrored = saved.mirrored;
    if (saved.pathReversed != _shown.pathReversed) _pathReversed = saved.pathReversed;
    if (saved.pathSpread != _shown.pathSpread) _pathSpread = saved.pathSpread;
    final newPath = !listEquals(saved.pathEntityIds, _shown.pathEntityIds);
    if (newPath) _path = saved.pathEntityIds;
    _shown = saved;
    // The preview of what is still unsaved is asked for again. Not from here: this runs during a build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (newPath) widget.controller.endTextPathPick();
      _preview();
    });
  }

  @override
  void dispose() {
    _contentText.dispose();
    for (final number in [_size, _rotation, _letterSpacing, _lineSpacing]) {
      number.text.dispose();
    }
    super.dispose();
  }

  /// The Text as the panel now has it. A field that cannot be read, or emptied content (a Text always has some), is left as saved.
  TextFields _draft() => TextFields(
        content: _contentText.text.trim().isEmpty ? _shown.content : _contentText.text,
        font: _font,
        bold: _bold,
        italic: _italic,
        size: _size.value ?? _shown.size,
        align: _align,
        verticalAlign: _verticalAlign,
        letterSpacing: _letterSpacing.value ?? _shown.letterSpacing,
        lineSpacing: _lineSpacing.value ?? _shown.lineSpacing,
        mirrored: _mirrored,
        rotationDegrees: _rotation.value ?? _shown.rotationDegrees,
        // Curves chosen here and deleted before Done are no choice. Those of the saved Text stay named, so that an undo finds them.
        pathEntityIds: _followsCurve || listEquals(_path, _shown.pathEntityIds) ? _path : const [],
        pathReversed: _pathReversed,
        pathSpread: _pathSpread,
      );

  bool get _followsCurve => widget.controller.hasTextPath(_path);

  /// Starts or ends the choosing of curves in the sketch.
  void _togglePathPick() {
    if (widget.controller.isPickingTextPath) return widget.controller.endTextPathPick();
    FocusManager.instance.primaryFocus?.unfocus(); // the keyboard would cover the sketch
    widget.controller.beginTextPathPick(_followsCurve ? _path : const [], (path) {
      if (!mounted) return;
      _change(() {
        _path = path;
        if (path.isEmpty) {
          _pathReversed = _pathSpread = false;
        } else {
          _mirrored = false; // the server has no mirrored text on a curve
        }
      });
    });
  }

  void _preview() => widget.controller.previewTextDraft(widget.textId, _draft());

  /// Every change the user makes goes through here.
  void _change([VoidCallback? change]) {
    setState(() => change?.call());
    _preview();
  }

  void _numberTyped(_Number number) => _change(() {
        if (number.value != null) number.error = null;
      });

  void _insert(String symbol) {
    final value = _contentText.value;
    final at = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
    final text = value.text.replaceRange(at.start, at.end, symbol);
    if (text.length > _maxContentLength) return;
    _contentText.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: at.start + symbol.length));
    _change();
  }

  void _selectFont(String name) => _change(() {
        _fontExpanded = false;
        _font = name;
        final font = _fontNamed(name);
        if (font?.bold == false) _bold = false;
        if (font?.italic == false) _italic = false;
      });

  TextFontDto? _fontNamed(String name) {
    for (final font in widget.controller.textFonts) {
      if (font.name == name) return font;
    }
    return null;
  }

  /// Saves every field the user has changed, as one edit, and closes. Stays open if a number cannot be read or the server
  /// refuses.
  Future<void> _done() async {
    if (_saving) return;
    // The rotation of a text on a curve is not used, and its field is not shown: what is left in it must not hold Done back unseen.
    final numbers = [_size, if (!_followsCurve) _rotation, _letterSpacing, _lineSpacing];
    setState(() {
      for (final number in numbers) {
        number.error = number.value == null ? number.problem : null;
        if (number.error != null && number != _size) _moreExpanded = true;
      }
    });
    if (numbers.any((number) => number.error != null)) return;
    // Counted from what the panel shows, not from what is saved by now: an edit still running is not to be put back.
    final changes = _draft().changesFrom(_shown);
    setState(() => _saving = true);
    var saved = false;
    try {
      saved = changes.isEmpty || await widget.controller.setTextFields(widget.textId, changes);
    } finally {
      if (mounted) setState(() => _saving = false); // whatever happened, the panel can still be closed
    }
    if (saved && mounted) _close();
  }

  void _close() {
    // Same deferral every other bar's own close/confirm action here uses (see `sketch_pattern_bar.dart`) - avoids tearing down
    // this widget (and its still-focused TextFields) from inside the very callback one of them triggered.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.controller.closeTextBar();
    });
  }

  Widget _numberField(String key, String label, String suffix, _Number number) => TextField(
        key: Key(key),
        controller: number.text,
        keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
        decoration: InputDecoration(
          labelText: label,
          suffixText: suffix,
          errorText: number.error,
          errorMaxLines: 2,
          border: const OutlineInputBorder(),
        ),
        onChanged: (_) => _numberTyped(number),
      );

  @override
  Widget build(BuildContext context) {
    final font = _fontNamed(_font);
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
            minLines: 1,
            maxLines: 4,
            maxLength: _maxContentLength,
            keyboardType: TextInputType.multiline,
            textInputAction: TextInputAction.newline,
            inputFormatters: [FilteringTextInputFormatter.deny(_refusedCharacters)],
            decoration: InputDecoration(
              labelText: 'Text',
              counterText: '',
              errorText: widget.controller.textDraftError,
              errorMaxLines: 3,
              border: const OutlineInputBorder(),
            ),
            onChanged: (_) => _change(),
          ),
          const SizedBox(height: 8),
          // Part of the text field as far as taps go, and never focused, so the keyboard stays up.
          TextFieldTapRegion(
            child: ExcludeFocus(
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  for (final symbol in _symbols)
                    OutlinedButton(
                      key: Key('textValueBarSymbol$symbol'),
                      style: OutlinedButton.styleFrom(minimumSize: const Size(40, 36), padding: EdgeInsets.zero),
                      onPressed: () => _insert(symbol),
                      child: Text(symbol, style: const TextStyle(fontSize: 16)),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          _fontPicker(),
          const SizedBox(height: 12),
          Row(
            children: [
              IconButton.outlined(
                key: const Key('textValueBarBold'),
                tooltip: 'Bold',
                isSelected: _bold,
                icon: const Icon(Icons.format_bold),
                onPressed: font?.bold == true || _bold ? () => _change(() => _bold = !_bold) : null,
              ),
              const SizedBox(width: 4),
              IconButton.outlined(
                key: const Key('textValueBarItalic'),
                tooltip: 'Italic',
                isSelected: _italic,
                icon: const Icon(Icons.format_italic),
                onPressed: font?.italic == true || _italic ? () => _change(() => _italic = !_italic) : null,
              ),
              const SizedBox(width: 12),
              Expanded(child: _numberField('textValueBarHeightField', 'Height', 'mm', _size)),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SegmentedButton<String>(
                key: const Key('textValueBarAlign'),
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: 'left', icon: Icon(Icons.format_align_left), tooltip: 'Align left'),
                  ButtonSegment(value: 'center', icon: Icon(Icons.format_align_center), tooltip: 'Align centre'),
                  ButtonSegment(value: 'right', icon: Icon(Icons.format_align_right), tooltip: 'Align right'),
                ],
                selected: {_align},
                onSelectionChanged: (selected) => _change(() => _align = selected.single),
              ),
              DropdownButton<String>(
                key: const Key('textValueBarVerticalAlign'),
                value: _verticalAlign,
                items: const [
                  DropdownMenuItem(value: 'baseline', child: Text('Baseline')),
                  DropdownMenuItem(value: 'top', child: Text('Top')),
                  DropdownMenuItem(value: 'middle', child: Text('Middle')),
                  DropdownMenuItem(value: 'bottom', child: Text('Bottom')),
                ],
                onChanged: (value) => _change(() => _verticalAlign = value!),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ..._pathFields(),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('textValueBarMore'),
              icon: Icon(_moreExpanded ? Icons.expand_less : Icons.expand_more),
              label: const Text('More'),
              onPressed: () => setState(() => _moreExpanded = !_moreExpanded),
            ),
          ),
          if (_moreExpanded) ...[
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: _numberField('textValueBarLetterSpacingField', 'Letter spacing', '%', _letterSpacing)),
                const SizedBox(width: 12),
                Expanded(child: _numberField('textValueBarLineSpacingField', 'Line spacing', '×', _lineSpacing)),
              ],
            ),
            if (!_followsCurve) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(child: _numberField('textValueBarRotationField', 'Rotation', '°', _rotation)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: SwitchListTile(
                      key: const Key('textValueBarMirrored'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Mirrored'),
                      value: _mirrored,
                      onChanged: (value) => _change(() => _mirrored = value),
                    ),
                  ),
                ],
              ),
            ],
          ],
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              // No Cancel while saving: it could not take back what is already on its way.
              ToolPanelKeys(onConfirm: _done, onCancel: _saving ? null : _close),
              TextButton(onPressed: _saving ? null : _close, child: const Text('Cancel')),
              const SizedBox(width: 8),
              FilledButton(onPressed: _saving ? null : _done, child: const Text('Done')),
            ],
          ),
        ],
      ),
    );
  }

  /// The curve the text follows: the button that starts and ends the choosing, and what a text on a curve has besides.
  List<Widget> _pathFields() {
    final picking = widget.controller.isPickingTextPath;
    final label = switch (_followsCurve ? _path.length : 0) {
      0 => 'Follow a curve',
      1 => 'Follows a curve',
      final count => 'Follows $count curves',
    };
    Widget toggle(String key, String title, bool value, ValueChanged<bool> onChanged) => Expanded(
          child: SwitchListTile(
            key: Key(key),
            contentPadding: EdgeInsets.zero,
            title: Text(title),
            value: value,
            onChanged: onChanged,
          ),
        );
    return [
      Align(
        alignment: Alignment.centerLeft,
        child: (picking ? FilledButton.icon : OutlinedButton.icon)(
          key: const Key('textValueBarFollowCurve'),
          icon: Icon(picking ? Icons.check : Icons.gesture),
          label: Text(label),
          onPressed: _saving ? null : _togglePathPick,
        ),
      ),
      if (picking)
        const Padding(
          padding: EdgeInsets.only(top: 4),
          child: Text('Tap joined curves in the sketch. Tap one again to take it off.'),
        ),
      if (_followsCurve)
        Row(
          children: [
            toggle('textValueBarPathReversed', 'Reversed', _pathReversed, (value) => _change(() => _pathReversed = value)),
            if (widget.controller.canSpreadTextOver(_path)) ...[
              const SizedBox(width: 12),
              toggle('textValueBarPathSpread', 'Spread', _pathSpread, (value) => _change(() => _pathSpread = value)),
            ],
          ],
        ),
    ];
  }

  /// Collapsed: a single tappable row naming the current font, in its own face. Expanded: every font the server has, in its groups,
  /// each in its own face (every one is an app asset too) - tapping a row, the current one included, closes the list again.
  Widget _fontPicker() {
    // A single tap target per row: an `InkWell` nested in another made the collapsed tile's tap re-select the current font
    // instead of expanding.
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
    const groups = {'simple': 'Simple', 'technical': 'Technical', 'decorative': 'Decorative'};
    final fonts = widget.controller.textFonts;
    return Column(
      key: const Key('textValueBarFontExpanded'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // The list has not arrived: the current font only, to close the list again.
        if (fonts.isEmpty) fontTile(_font, selected: true, showChevron: true, onTap: () => _selectFont(_font)),
        for (final MapEntry(key: group, value: heading) in groups.entries)
          if (fonts.any((font) => font.group == group)) ...[
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 4),
              child: Text(heading, style: Theme.of(context).textTheme.titleSmall),
            ),
            for (final font in fonts.where((font) => font.group == group))
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: fontTile(font.name, selected: font.name == _font, showChevron: false, onTap: () => _selectFont(font.name)),
              ),
          ],
      ],
    );
  }
}
