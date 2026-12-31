import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../api/fabrication_api.dart';
import '../api/sketch_api_client.dart' show ApiException;
import '../viewport3d/latest_call.dart';
import 'cut_list.dart';
import 'frame_card.dart';
import 'number_box.dart';
import 'section_drawing.dart' show mmText;

/// The cut list of a part while it is looked at, and the row that is lit up.
class CutListModel extends ChangeNotifier {
  CutListModel(this._api);

  final FabricationApi Function() _api;
  final LatestCall _call = LatestCall();

  String? _partId;
  bool get isOpen => _partId != null;

  CutList? list;
  String? error;
  int _loading = 0;
  bool get loading => _loading > 0;
  BuyingSettings buying = const BuyingSettings();
  bool _buyingRead = false;
  Timer? _later;

  /// The number of the lit row.
  int? chosen;
  CutItem? get chosenItem => list?.items.where((i) => i.number == chosen).firstOrNull;

  void open(String partId) {
    _partId = partId;
    list = null;
    error = null;
    chosen = null;
    unawaited(refresh());
  }

  void close() {
    _partId = null;
    chosen = null;
    list = null;
    _later?.cancel();
    if (!_disposed) notifyListeners();
  }

  /// Asks for the list again: the part has changed.
  Future<void> refresh() async {
    _later?.cancel();
    final partId = _partId;
    if (partId == null) return;
    _loading++;
    notifyListeners();
    try {
      if (!_buyingRead) {
        buying = await BuyingSettings.load();
        _buyingRead = true;
      }
      await _call.run(() => _api().cutList(partId, buying), (answer) {
        if (_partId != partId) return;
        // The numbers go by what else there is: the lit row stays with its bodies.
        final lit = chosenItem?.bodyIds.firstOrNull;
        list = answer;
        chosen = lit == null ? null : answer.itemOf(lit)?.number;
        error = null;
      });
    } on ApiException catch (e) {
      if (_partId == partId) error = e.message;
    } finally {
      _loading--;
      if (!_disposed) notifyListeners();
    }
  }

  void choose(int? number) {
    chosen = number;
    notifyListeners();
  }

  /// The row of [bodyId] lights up; false when it is no piece of the list.
  bool chooseBody(String bodyId) {
    final item = list?.itemOf(bodyId);
    if (item == null) return false;
    choose(item.number);
    return true;
  }

  /// Kept, and the bars are worked out again when no more is typed.
  void setBuying(BuyingSettings to) {
    buying = to;
    unawaited(to.save());
    notifyListeners();
    _later?.cancel();
    _later = Timer(const Duration(milliseconds: 400), () => unawaited(refresh()));
  }

  /// The list as a file of the user's choice. False when they chose none.
  Future<bool> export(String name) async {
    final bytes = await _api().cutListFile(_partId!, buying);
    return await FilePicker.saveFile(dialogTitle: 'Save the cut list', fileName: name, bytes: bytes) != null;
  }

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _partId = null;
    _later?.cancel();
    super.dispose();
  }
}

/// The cut list and the bars to buy for it, beside the view. A tap on a row lights up its members, and one on a member its row.
class CutListPanel extends StatefulWidget {
  const CutListPanel({super.key, required this.model, required this.fileName, required this.featureName, required this.onClose, this.onItem});

  final CutListModel model;

  /// For the CSV.
  final String fileName;
  final String Function(String featureId) featureName;
  final VoidCallback onClose;

  /// A row was tapped.
  final VoidCallback? onItem;

  @override
  State<CutListPanel> createState() => _CutListPanelState();
}

class _CutListPanelState extends State<CutListPanel> {
  CutListModel get model => widget.model;
  bool _bars = false;
  bool _saving = false;
  String? _said;
  int? _shown;
  final Map<int, GlobalKey> _rows = {};

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _said = null;
    });
    String? said;
    try {
      if (await model.export(widget.fileName)) said = 'Saved';
    } on ApiException catch (e) {
      said = e.message;
    } on Exception catch (e) {
      said = 'The file could not be saved: $e';
    }
    if (mounted) {
      setState(() {
        _saving = false;
        _said = said;
      });
    }
  }

  /// The row of a member that was tapped in the view comes into sight.
  void _follow() {
    final chosen = model.chosen;
    if (chosen == _shown) return;
    _shown = chosen;
    if (chosen == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_rows[chosen]?.currentContext case final row? when mounted) {
        unawaited(Scrollable.ensureVisible(row, alignment: 0.5, duration: const Duration(milliseconds: 200)));
      }
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: model, builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    final list = model.list, theme = Theme.of(context), small = theme.textTheme.bodySmall;
    _follow();
    return FrameCard(
      key: const ValueKey('cut-list-panel'),
      title: 'Cut list',
      about: list == null
          ? ''
          : [
              list.pieceCount == 1 ? '1 piece' : '${list.pieceCount} pieces',
              '${(list.lengthMm / 1000).toStringAsFixed(2)} m',
              list.items.isEmpty ? null : list.massKg == null ? 'mass not known' : '${list.massKg!.toStringAsFixed(1)} kg',
            ].nonNulls.join('  ·  '),
      busy: model.loading || _saving,
      fixedHeight: true,
      onClose: widget.onClose,
      actions: [
        IconButton(
          key: const ValueKey('cut-list-csv'),
          tooltip: 'Save as CSV',
          icon: const Icon(Icons.save_alt),
          onPressed: list == null || list.items.isEmpty || _saving ? null : () => unawaited(_save()),
        ),
      ],
      children: [
        SegmentedButton<bool>(
          key: const ValueKey('cut-list-tabs'),
          showSelectedIcon: false,
          segments: const [ButtonSegment(value: false, label: Text('Pieces')), ButtonSegment(value: true, label: Text('Bars to buy'))],
          selected: {_bars},
          onSelectionChanged: (to) => setState(() => _bars = to.single),
        ),
        const SizedBox(height: 6),
        if (_said != null) Text(_said!, key: const ValueKey('cut-list-said'), style: small),
        if (model.error != null)
          Row(children: [
            Expanded(child: Text(model.error!, key: const ValueKey('cut-list-error'), style: small?.copyWith(color: theme.colorScheme.error))),
            TextButton(key: const ValueKey('cut-list-retry'), onPressed: () => unawaited(model.refresh()), child: const Text('Try again')),
          ]),
        if (_bars && (list != null || model.error != null)) 
          // One and the same when the error above it goes: someone is typing in it.
          Column(key: const ValueKey('bars-settings'), crossAxisAlignment: CrossAxisAlignment.stretch, children: _settings()),
        if (list != null) ...[
          if (list.items.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('No members yet', textAlign: TextAlign.center)),
          if (!_bars) ..._pieces(list) else ..._buying(list),
          for (final e in list.notCounted.entries)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '${e.value} ${e.value == 1 ? 'copy' : 'copies'} made by ${widget.featureName(e.key)} ${e.value == 1 ? 'is' : 'are'} not counted: joined with something else',
                key: ValueKey('cut-list-not-counted-${e.key}'),
                style: small?.copyWith(color: theme.colorScheme.error),
              ),
            ),
        ],
      ],
    );
  }

  List<Widget> _pieces(CutList list) {
    final theme = Theme.of(context), small = theme.textTheme.bodySmall;
    return [
      for (final i in list.items)
        Material(
          key: _rows.putIfAbsent(i.number, GlobalKey.new),
          color: i.number == model.chosen ? theme.colorScheme.secondaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            key: ValueKey('cut-item-${i.number}'),
            borderRadius: BorderRadius.circular(8),
            onTap: () {
              _shown = i.number == model.chosen ? null : i.number; // It is in sight.
              model.choose(_shown);
              widget.onItem?.call();
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(width: 26, child: Text('${i.number}', style: const TextStyle(fontWeight: FontWeight.bold))),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('${i.quantity} × ${i.of.section}'),
                    Text(
                      [i.endsWords, if (i.handed) 'has a mirror image', i.of.material.isEmpty ? 'no material' : i.of.material].join('  ·  '),
                      style: small,
                    ),
                  ]),
                ),
                const SizedBox(width: 8),
                Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text('${i.lengthMm.toStringAsFixed(1)} mm'),
                  Text(i.massTotalKg == null ? '' : '${i.massTotalKg!.toStringAsFixed(2)} kg', style: small),
                ]),
              ]),
            ),
          ),
        ),
    ];
  }

  /// Also there without a list, so that a number the server refused can be put right.
  List<Widget> _settings() {
    final buying = model.buying;
    return [
      const SizedBox(height: 6),
      Wrap(spacing: 10, runSpacing: 10, children: [
        NumberBox(
          key: const ValueKey('bars-stock'),
          label: 'Bar length',
          value: buying.stockMm,
          above: 0,
          most: BuyingSettings.mostStockMm,
          onChanged: (v) => model.setBuying(buying.copyWith(stockMm: v)),
        ),
        NumberBox(
          key: const ValueKey('bars-kerf'),
          label: 'Saw cut',
          value: buying.kerfMm,
          least: 0,
          most: BuyingSettings.mostKerfMm,
          width: 92,
          onChanged: (v) => model.setBuying(buying.copyWith(kerfMm: v)),
        ),
        NumberBox(
          key: const ValueKey('bars-trim'),
          label: 'End trim',
          value: buying.trimMm,
          least: 0,
          most: BuyingSettings.mostTrimMm,
          onChanged: (v) => model.setBuying(buying.copyWith(trimMm: v)),
        ),
      ]),
    ];
  }

  List<Widget> _buying(CutList list) {
    final theme = Theme.of(context), small = theme.textTheme.bodySmall, buying = model.buying;
    final sections = <String, List<CutBar>>{for (final i in list.items) i.of.section: []};
    for (final b in list.bars) {
      (sections[b.of.section] ??= []).add(b);
    }
    return [
      const SizedBox(height: 8),
      Text(
        '${list.barCount} ${list.barCount == 1 ? 'bar' : 'bars'}${list.leastBars < list.barCount ? ', perhaps ${list.leastBars}' : ''}',
        key: const ValueKey('bars-count'),
        style: const TextStyle(fontWeight: FontWeight.bold),
      ),
      for (final e in sections.entries) ...[
        Row(children: [
          Expanded(child: Text(e.key, style: theme.textTheme.titleSmall)),
          TextButton.icon(
            key: ValueKey('bars-lengths-${e.key}'),
            icon: const Icon(Icons.edit_outlined, size: 16),
            label: Text('${BuyingSettings.lengthsText(buying.lengthsOf(e.key))} mm'),
            onPressed: () => unawaited(_askLengths(e.key)),
          ),
        ]),
        for (final (n, b) in e.value.indexed)
          Padding(
            key: ValueKey('bar-${e.key}-$n'),
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(children: [
                Expanded(child: Text('${b.quantity} × ${mmText(b.stockMm)} mm', style: small)),
                Text('${b.offcutMm.toStringAsFixed(0)} mm left', style: small),
              ]),
              const SizedBox(height: 2),
              BarDrawing(bar: b, buying: buying, chosen: model.chosen),
            ]),
          ),
      ],
      for (final t in list.tooLong)
        Text(
          'Item ${t.item} (${t.quantity} × ${t.lengthMm.toStringAsFixed(0)} mm) is longer than any bar of ${t.of.section}',
          key: ValueKey('bars-too-long-${t.item}'),
          style: small?.copyWith(color: theme.colorScheme.error),
        ),
    ];
  }

  Future<void> _askLengths(String section) async {
    final lengths = await showDialog<List<double>>(
      context: context,
      builder: (_) => _LengthsDialog(section: section, lengths: model.buying.bySection[section] ?? const [], usual: model.buying.stockMm),
    );
    if (lengths != null) model.setBuying(model.buying.withLengths(section, lengths));
  }
}

class _LengthsDialog extends StatefulWidget {
  const _LengthsDialog({required this.section, required this.lengths, required this.usual});

  final String section;
  final List<double> lengths;
  final double usual;

  @override
  State<_LengthsDialog> createState() => _LengthsDialogState();
}

class _LengthsDialogState extends State<_LengthsDialog> {
  late final TextEditingController _text = TextEditingController(text: BuyingSettings.lengthsText(widget.lengths));

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final read = BuyingSettings.readLengths(_text.text);
    void done() => Navigator.of(context).pop(read);
    return AlertDialog(
      title: Text('Bars of ${widget.section}'),
      content: TextField(
        key: const ValueKey('bars-lengths'),
        controller: _text,
        autofocus: true,
        keyboardType: TextInputType.text,
        onChanged: (_) => setState(() {}),
        onSubmitted: read == null ? null : (_) => done(),
        decoration: InputDecoration(
          labelText: 'Lengths you can buy, in mm',
          hintText: mmText(widget.usual),
          helperText: 'For example 6100, 7500. Empty: the usual ${mmText(widget.usual)} mm',
          helperMaxLines: 2,
          errorText: read == null ? 'Lengths with commas between them' : null,
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(key: const ValueKey('bars-lengths-ok'), onPressed: read == null ? null : done, child: const Text('OK')),
      ],
    );
  }
}

/// A bar to scale with its pieces, each with its number of the cut list, and what is left of it.
class BarDrawing extends StatelessWidget {
  const BarDrawing({super.key, required this.bar, required this.buying, this.chosen});

  final CutBar bar;
  final BuyingSettings buying;
  final int? chosen;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return CustomPaint(
      size: const Size(double.infinity, 26),
      painter: _BarPainter(
        bar: bar,
        kerf: buying.kerfMm,
        trim: buying.trimMm,
        chosen: chosen,
        piece: scheme.primaryContainer,
        lit: scheme.primary,
        words: scheme.onPrimaryContainer,
        litWords: scheme.onPrimary,
        left: scheme.surfaceContainerHighest,
        line: scheme.outline,
      ),
    );
  }

  /// Where each piece lies along [bar], in mm from its start.
  static List<(double, double)> places(CutBar bar, double kerf, double trim) {
    final places = <(double, double)>[];
    var at = trim;
    for (final p in bar.pieces) {
      places.add((at, at + p.lengthMm));
      at += p.lengthMm + kerf;
    }
    return places;
  }
}

class _BarPainter extends CustomPainter {
  _BarPainter({
    required this.bar,
    required this.kerf,
    required this.trim,
    required this.chosen,
    required this.piece,
    required this.lit,
    required this.words,
    required this.litWords,
    required this.left,
    required this.line,
  });

  final CutBar bar;
  final double kerf, trim;
  final int? chosen;
  final Color piece, lit, words, litWords, left, line;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / bar.stockMm;
    final whole = Offset.zero & size;
    final edge = Paint()
      ..color = line
      ..style = PaintingStyle.stroke;
    canvas.drawRect(whole, Paint()..color = left);
    for (final (i, (from, to)) in BarDrawing.places(bar, kerf, trim).indexed) {
      final item = bar.pieces[i].item, on = item == chosen;
      final box = Rect.fromLTRB(from * scale, 0, to * scale, size.height);
      canvas
        ..drawRect(box, Paint()..color = on ? lit : piece)
        ..drawRect(box, edge);
      final label = TextPainter(
        text: TextSpan(text: '$item', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: on ? litWords : words)),
        textDirection: TextDirection.ltr,
      )..layout();
      if (label.width <= box.width - 2) label.paint(canvas, box.center - Offset(label.width / 2, label.height / 2));
      label.dispose();
    }
    canvas.drawRect(whole, edge);
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      old.bar != bar || old.kerf != kerf || old.trim != trim || old.chosen != chosen || old.piece != piece || old.lit != lit;
}
