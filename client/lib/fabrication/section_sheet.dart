import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../api/document_api_client.dart' show MaterialAssignmentDto;
import '../api/fabrication_api.dart';
import '../api/sketch_api_client.dart' show ApiException;
import '../layout/adaptive_sheet.dart';
import '../materials/material_store.dart';
import 'describe_section.dart';
import 'fabrication_state.dart';
import 'keep_section.dart';
import 'own_section_files.dart';
import 'own_sections.dart';
import 'section_catalogue.dart';
import 'section_drawing.dart';
import 'section_preferences.dart';

/// Asks for a section and its material. [current]: the one to begin with; else the one used last. Null when nothing is chosen. [own]: the
/// server can draw and check sections of the user's own, so "My sections" can be added to.
Future<SectionChoice?> showSectionSheet(BuildContext context, {required FabricationApi api, SectionChoice? current, bool own = true}) =>
    showAdaptiveSheet<SectionChoice>(
      context: context,
      isScrollControlled: true,
      builder: (_) => SectionSheet(api: api, current: current, own: own),
    );

/// The sizes that can be typed for a shape, in the order they are asked for. [optional] ones may be left at 0.
const Map<String, List<({String key, String label, bool optional})>> typedSizes = {
  'tube_rect': [
    (key: 'h', label: 'Height', optional: false),
    (key: 'b', label: 'Width', optional: false),
    (key: 't', label: 'Wall', optional: false),
    (key: 'ro', label: 'Outer radius', optional: true),
  ],
  'tube_round': [(key: 'd', label: 'Diameter', optional: false), (key: 't', label: 'Wall', optional: false)],
  'angle': [
    (key: 'h', label: 'Height', optional: false),
    (key: 'b', label: 'Width', optional: false),
    (key: 't', label: 'Thickness', optional: false),
    (key: 'r1', label: 'Inner radius', optional: true),
    (key: 'r2', label: 'Toe radius', optional: true),
  ],
  'channel': _flanged,
  'beam': _flanged,
  'tee': _flanged,
  'bar_round': [(key: 'd', label: 'Diameter', optional: false)],
  'bar_rect': [(key: 'h', label: 'Height', optional: false), (key: 'b', label: 'Width', optional: false)],
};

const List<({String key, String label, bool optional})> _flanged = [
  (key: 'h', label: 'Height', optional: false),
  (key: 'b', label: 'Width', optional: false),
  (key: 'tw', label: 'Web', optional: false),
  (key: 'tf', label: 'Flange', optional: false),
  (key: 'r', label: 'Inner radius', optional: true),
];

const Map<String, String> shapeNames = {
  'tube_rect': 'Square or rectangular tube',
  'tube_round': 'Round tube',
  'angle': 'Angle',
  'channel': 'Channel',
  'beam': 'I or H beam',
  'tee': 'Tee',
  'bar_round': 'Round bar',
  'bar_rect': 'Flat or square bar',
};

/// All the `dims` of [shape] from what was typed, and the name of the section; what is not asked for follows from the rest.
({Map<String, double> dims, String name}) typedSection(String shape, Map<String, double> typed) {
  double at(String key) => typed[key] ?? 0;
  String by(List<String> keys) => [for (final k in keys) mmText(at(k))].join('x');
  final square = at('h') == at('b');
  return switch (shape) {
    'tube_rect' => (
        dims: {'h': at('h'), 'b': at('b'), 't': at('t'), 'ro': at('ro'), 'ri': math.max(at('ro') - at('t'), 0)},
        name: '${square ? 'SHS' : 'RHS'} ${by(['h', 'b', 't'])}',
      ),
    'tube_round' => (dims: {'d': at('d'), 't': at('t')}, name: 'CHS ${by(['d', 't'])}'),
    'angle' => (
        dims: {'h': at('h'), 'b': at('b'), 't': at('t'), 'r1': at('r1'), 'r2': at('r2')},
        name: 'L ${by(['h', 'b', 't'])}',
      ),
    'channel' => (
        dims: {'h': at('h'), 'b': at('b'), 'tw': at('tw'), 'tf': at('tf'), 'r1': at('r'), 'r2': 0, 'slope': 0},
        name: 'Channel ${by(['h', 'b', 'tw', 'tf'])}',
      ),
    'beam' => (
        dims: {'h': at('h'), 'b': at('b'), 'tw': at('tw'), 'tf': at('tf'), 'r': at('r'), 'slope': 0},
        name: 'Beam ${by(['h', 'b', 'tw', 'tf'])}',
      ),
    'tee' => (
        dims: {'h': at('h'), 'b': at('b'), 'tw': at('tw'), 'tf': at('tf'), 'r': at('r')},
        name: 'Tee ${by(['h', 'b', 'tw', 'tf'])}',
      ),
    'bar_round' => (dims: {'d': at('d')}, name: 'Round ${by(['d'])}'),
    _ => (dims: {'h': at('h'), 'b': at('b')}, name: square ? 'Square ${by(['h'])}' : 'Flat ${by(['b', 'h'])}'),
  };
}

/// What the fields show for [dims]: a channel's inner radius is `r1`.
double _typedFrom(Map<String, double> dims, String key) => dims[key] ?? (key == 'r' ? dims['r1'] : null) ?? 0;

const List<String> _shapeOrder = ['tube_rect', 'tube_round', 'angle', 'channel', 'beam', 'tee', 'bar_rect', 'bar_round'];

enum _Page { families, sizes, typing }

class SectionSheet extends StatefulWidget {
  const SectionSheet({super.key, required this.api, this.current, this.own = true});

  final FabricationApi api;
  final SectionChoice? current;
  final bool own;

  @override
  State<SectionSheet> createState() => _SectionSheetState();
}

class _SectionSheetState extends State<SectionSheet> {
  SectionCatalogue? _catalogue;
  SectionPreferences? _prefs;
  String? _loadError;

  _Page _page = _Page.families;
  SectionFamily? _family;
  final TextEditingController _search = TextEditingController();

  SteelSection? _section;
  MaterialAssignmentDto? _material;

  // The drawing of [_section], or why it cannot be made.
  SectionOutline? _outline;
  String? _outlineError;
  int _outlineAsked = 0;

  /// The last section the server drew: a typed one that it has not drawn may be impossible.
  SteelSection? _drawn;
  Timer? _debounce;

  String _shape = 'tube_rect';
  final Map<String, TextEditingController> _fields = {};
  // Until it is typed, the outer radius of a tube follows its wall.
  bool _radiusTyped = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    for (final f in _fields.values) {
      f.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loadError = null);
    try {
      final (catalogue, prefs, _, _) =
          await (widget.api.sections(), SectionPreferences.load(), MaterialStore.load(), OwnSectionStore.load()).wait;
      if (!mounted) return;
      setState(() {
        _catalogue = catalogue;
        _prefs = prefs;
      });
      final first = widget.current ?? prefs.last ?? _starter(catalogue);
      if (first != null) _choose(first.section, material: first.material);
    } on ParallelWaitError<Object?, Object?> catch (e) {
      final cause = switch (e.errors) { (final AsyncError a, _, _, _) => a.error, _ => e };
      if (mounted) setState(() => _loadError = cause is ApiException ? cause.message : 'The sections could not be read');
    }
  }

  /// For the very first time.
  static SectionChoice? _starter(SectionCatalogue catalogue) {
    final family = catalogue.family('shs_cold') ?? catalogue.families.firstOrNull;
    final size = family?.sizes.where((s) => s.name == 'SHS 50x50x3').firstOrNull ?? family?.commonFirst.firstOrNull;
    if (family == null || size == null) return null;
    return SectionChoice(family.sectionOf(size), catalogue.materialsOf(family).firstOrNull);
  }

  void _choose(SteelSection section, {MaterialAssignmentDto? material}) {
    final family = _catalogue!.family(section.family);
    setState(() {
      _section = section;
      _outlineError = null; // it was about the section before
      if (material != null) {
        _material = material;
      } else if (family != null && !family.materialIds.contains(_material?.materialId)) {
        _material = _catalogue!.materialsOf(family).firstOrNull ?? _material;
      }
    });
    unawaited(_draw());
  }

  Future<void> _draw() async {
    final section = _section;
    final asked = ++_outlineAsked;
    if (section == null) {
      setState(() {
        _outline = null;
        _outlineError = null;
      });
      return;
    }
    try {
      final outline = await widget.api.outline(section.shape, section.dims, own: section.outline);
      if (!mounted || asked != _outlineAsked) return;
      setState(() {
        _outline = outline;
        _drawn = section;
        _outlineError = null;
      });
    } on ApiException catch (e) {
      if (!mounted || asked != _outlineAsked) return;
      setState(() {
        _outline = null;
        _outlineError = e.message;
      });
    }
  }

  SectionChoice? get _choice => _section == null ? null : SectionChoice(_section!, _material);

  /// Of the catalogue in a material it is sold in; else worked out from the drawing.
  double? get _kgPerM {
    final section = _section;
    if (section == null) return null;
    final size = _catalogue?.sizeOf(section);
    final family = _catalogue?.family(section.family);
    if (size?.kgPerM != null && (_material == null || (family?.materialIds.contains(_material!.materialId) ?? false))) return size!.kgPerM;
    final outline = _outline;
    return outline == null ? null : outline.kgPerMSteel * (_material?.densityGCm3 ?? 7.85) / 7.85;
  }

  // --- Typing a size ---

  TextEditingController _field(String key) => _fields.putIfAbsent(key, TextEditingController.new);

  double? _typed(String key) => double.tryParse(_field(key).text.trim().replaceAll(',', '.'));

  void _startTyping() {
    final from = _section;
    setState(() {
      _page = _Page.typing;
      _search.clear();
      _shape = from != null && typedSizes.containsKey(from.shape) ? from.shape : 'tube_rect';
      _radiusTyped = from != null && from.shape == 'tube_rect' && from.source == 'typed';
      _fillFields(from?.shape == _shape ? from!.dims : const {});
    });
    _typedNow();
  }

  static const Map<String, double> _usual = {'h': 50, 'b': 50, 'd': 50, 't': 3, 'tw': 6, 'tf': 8};

  void _fillFields(Map<String, double> dims) {
    for (final s in typedSizes[_shape]!) {
      final value = dims.isEmpty ? (_usual[s.key] ?? 0) : _typedFrom(dims, s.key);
      _field(s.key).text = mmText(value);
    }
    if (dims.isEmpty) _radiusFollows();
  }

  /// The corner of a cold formed tube (EN 10219-2): 2, 2.5 or 3 times the wall.
  void _radiusFollows() {
    if (_shape != 'tube_rect' || _radiusTyped) return;
    final t = _typed('t');
    if (t != null && t > 0) _field('ro').text = mmText(t * (t <= 6 ? 2 : t <= 10 ? 2.5 : 3));
  }

  void _setShape(String shape) {
    setState(() {
      _shape = shape;
      _radiusTyped = false;
      _fillFields(const {});
    });
    _typedNow();
  }

  String? _fieldError(({String key, String label, bool optional}) size) {
    final v = _typed(size.key);
    if (v == null || !v.isFinite || v < 0) return 'A number';
    return v == 0 && !size.optional ? 'Above 0' : null;
  }

  bool get _typedOk => typedSizes[_shape]!.every((s) => _fieldError(s) == null);

  void _typedNow() {
    _debounce?.cancel();
    if (!_typedOk) {
      _outlineAsked++;
      setState(() {
        _section = null;
        _outlineError = null;
      });
      return;
    }
    final made = typedSection(_shape, {for (final s in typedSizes[_shape]!) s.key: _typed(s.key)!});
    setState(() => _section = SteelSection.of(
          key: made.name,
          family: 'typed',
          name: made.name,
          standard: null,
          shape: _shape,
          dims: made.dims,
          source: 'typed',
        ));
    _debounce = Timer(const Duration(milliseconds: 300), () => unawaited(_draw()));
  }

  // --- Going on ---

  /// A size of the catalogue is good without its drawing; a typed or drawn one only when the server has drawn it.
  bool get _canUse =>
      _choice != null && _loadError == null && (_section!.source == 'catalogue' || _outlineError == null && _drawn == _section);

  Future<void> _use() async {
    final choice = _choice;
    if (choice == null || !_canUse) return;
    await _prefs?.used(choice);
    if (mounted) Navigator.of(context).pop(choice);
  }

  Future<void> _pickMaterial() async {
    final family = _section == null ? null : _catalogue?.family(_section!.family);
    final sold = family == null ? _catalogue!.materials.values.toList() : _catalogue!.materialsOf(family);
    final picked = await pickSectionMaterial(context,
        sold: sold, heading: family == null ? 'Usual for sections' : 'Sold in', selected: _material?.materialId);
    if (picked != null && mounted) setState(() => _material = picked);
  }

  // --- My sections ---

  void _say(String message) {
    unawaited(showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        content: SingleChildScrollView(child: Text(message, key: const ValueKey('own-message'))),
        actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('OK'))],
      ),
    ));
  }

  Future<void> _describe() async {
    final kept = await showDescribeSection(context, api: widget.api);
    if (kept == null || !mounted) return;
    setState(() {
      _page = _Page.families;
      _search.clear();
    });
    _choose(kept.section, material: kept.material);
  }

  /// The section in the panel below and in the chips is the library's, so both follow it. A material picked here stays, unless it is the
  /// library's that has changed.
  Future<void> _changed(OwnSection was, OwnSection now) async {
    await _prefs?.replaceOwn(now.id, now.section, was: was.material, now: now.material);
    if (!mounted) return;
    if (_section?.source == 'own' && _section?.key == now.id) {
      final other = was.material?.materialId != now.material?.materialId;
      _choose(now.section, material: other ? now.material : _material);
    } else {
      setState(() {});
    }
  }

  Future<void> _ownMenu(OwnSection section, String chosen) async {
    switch (chosen) {
      case 'edit':
        final now = await showKeepSection(context, api: widget.api, existing: section);
        if (now != null) await _changed(section, now);
      case 'checked':
        final now = section.copyWith(aiUnchecked: false);
        await OwnSectionStore.update(now);
        await _changed(section, now);
      case 'export':
        await _export([section], section.name);
      case 'delete':
        final yes = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('Delete "${section.name}"?'),
            content: const Text('It goes from My sections. Parts that use it keep it.'),
            actions: [
              TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
              FilledButton(
                key: const ValueKey('own-delete-yes'),
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Delete'),
              ),
            ],
          ),
        );
        if (yes != true) return;
        await OwnSectionStore.delete(section.id);
        await _prefs?.replaceOwn(section.id, null);
        if (!mounted) return;
        // What a part already has stays chosen.
        final gone = _section?.source == 'own' && _section?.key == section.id && widget.current?.section != _section;
        if (!gone) return setState(() {});
        final next = _prefs?.last ?? _starter(_catalogue!);
        if (next != null) _choose(next.section, material: next.material);
    }
  }

  Future<void> _export(List<OwnSection> sections, String name) async {
    try {
      await saveSectionsFile(sectionsFileName(name), utf8.encode(OwnSectionStore.fileText(sections)));
    } catch (e) {
      if (mounted) _say('The file could not be saved: $e');
    }
  }

  Future<void> _import() async {
    final List<OwnSection> read;
    try {
      final text = await pickSectionsText();
      if (text == null) return;
      read = OwnSectionStore.readFile(text);
    } on FormatException catch (e) {
      if (mounted) _say(e.message);
      return;
    } catch (e) {
      if (mounted) _say('The file could not be read: $e');
      return;
    }
    var added = 0, had = 0;
    final refused = <String>[];
    for (final section in read) {
      // The server checks each as it does a new one: the file may have been written by hand.
      try {
        await widget.api.outline('own', const {}, own: section.outline);
      } on ApiException catch (e) {
        refused.add('${section.name}: ${e.message}');
        continue;
      }
      await OwnSectionStore.take(section) ? added++ : had++;
    }
    if (!mounted) return;
    setState(() {});
    _say([
      'Added: $added',
      if (had > 0) 'Already there: $had',
      if (refused.isNotEmpty) 'Not added:\n${refused.join('\n')}',
    ].join('\n'));
  }

  Widget _ownRow(OwnSection own) {
    final section = own.section;
    final facts = [own.material?.name, if (own.aiUnchecked) 'Drawn by AI, not checked'].nonNulls.join('  ·  ');
    return ListTile(
      key: ValueKey('section-own-${own.id}'),
      dense: true,
      leading: const ShapeIcon('own'),
      title: Text(own.name),
      subtitle: facts.isEmpty ? null : Text(facts),
      selected: section == _section,
      selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
      selectedColor: Theme.of(context).colorScheme.onSecondaryContainer,
      trailing: PopupMenuButton<String>(
        key: ValueKey('own-menu-${own.id}'),
        tooltip: 'More for ${own.name}',
        onSelected: (chosen) => unawaited(_ownMenu(own, chosen)),
        itemBuilder: (context) => [
          const PopupMenuItem(value: 'edit', child: Text('Name and material')),
          if (own.aiUnchecked) const PopupMenuItem(value: 'checked', child: Text('I have checked its sizes')),
          const PopupMenuItem(value: 'export', child: Text('Export')),
          const PopupMenuItem(value: 'delete', child: Text('Delete')),
        ],
      ),
      onTap: () {
        FocusScope.of(context).unfocus();
        _choose(section, material: own.material);
      },
    );
  }

  List<Widget> _mine() {
    final mine = OwnSectionStore.all;
    if (mine.isEmpty && !widget.own) return const [];
    return [
      const SectionHeading(ownSectionFamily),
      for (final own in mine) _ownRow(own),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Wrap(
          children: [
            if (widget.own) ...[
              TextButton.icon(
                key: const ValueKey('own-describe'),
                onPressed: () => unawaited(_describe()),
                icon: const Icon(Icons.auto_awesome_outlined, size: 18),
                label: const Text('Describe or show a section'),
              ),
              TextButton.icon(
                key: const ValueKey('own-import'),
                onPressed: () => unawaited(_import()),
                icon: const Icon(Icons.file_open_outlined, size: 18),
                label: const Text('Import'),
              ),
            ],
            if (mine.isNotEmpty)
              TextButton.icon(
                key: const ValueKey('own-export-all'),
                onPressed: () => unawaited(_export(mine, 'my-sections')),
                icon: const Icon(Icons.save_alt, size: 18),
                label: const Text('Export all'),
              ),
          ],
        ),
      ),
    ];
  }

  void _back() => setState(() {
        if (_page == _Page.typing && _section == null) {
          final last = widget.current ?? _prefs?.last ?? _starter(_catalogue!);
          _section = last?.section;
          _material = last?.material ?? _material;
          unawaited(_draw());
        }
        _page = _Page.families;
        _family = null;
      });

  @override
  Widget build(BuildContext context) {
    final height = MediaQuery.sizeOf(context).height;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final inDialog = AdaptiveSheetScope.isInside(context);
    return Padding(
      padding: EdgeInsets.only(bottom: inDialog ? 0 : keyboard),
      child: SizedBox(
        height: inDialog ? height * 0.85 : math.min(height * 0.88, height - keyboard - 40),
        child: SafeArea(
          top: false,
          child: _catalogue == null ? _waiting() : _content(keyboard: keyboard > 0),
        ),
      ),
    );
  }

  Widget _waiting() => Center(
        child: _loadError == null
            ? const CircularProgressIndicator()
            : Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(_loadError!, textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: () => unawaited(_load()), child: const Text('Try again')),
                ]),
              ),
      );

  /// [keyboard]: it is up. On a phone held sideways that leaves room for the field and the list alone.
  Widget _content({required bool keyboard}) => LayoutBuilder(
        builder: (context, room) => _parts(small: keyboard || room.maxHeight < 440, least: keyboard && room.maxHeight < 330),
      );

  Widget _parts({required bool small, required bool least}) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!least) Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
          child: Row(children: [
            if (_page != _Page.families)
              IconButton(key: const ValueKey('section-back'), tooltip: 'Back', icon: const Icon(Icons.arrow_back), onPressed: _back),
            Expanded(
              child: Text(
                  switch (_page) {
                    _Page.families => 'Section',
                    _Page.sizes => _family!.name,
                    _Page.typing => 'Type a size',
                  },
                  style: theme.textTheme.titleMedium),
            ),
            if (_page != _Page.typing)
              TextButton.icon(
                key: const ValueKey('section-type'),
                onPressed: _startTyping,
                icon: const Icon(Icons.edit_outlined, size: 18),
                label: const Text('Type a size'),
              ),
          ]),
        ),
        // Keys: a field must not lose the focus, and with it the keyboard, when the title above it goes.
        if (_page != _Page.typing)
          Padding(
            key: const ValueKey('section-search-row'),
            padding: EdgeInsets.fromLTRB(16, least ? 8 : 0, 16, 8),
            child: TextField(
              key: const ValueKey('section-search'),
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.search),
                hintText: 'Search: 50x50x3, IPE 200',
                border: const OutlineInputBorder(),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(tooltip: 'Clear', icon: const Icon(Icons.close), onPressed: () => setState(_search.clear)),
              ),
            ),
          ),
        Expanded(
          key: const ValueKey('section-body'),
          child: _page == _Page.typing
              ? _typing()
              : _search.text.trim().isNotEmpty
                  ? _found()
                  : _page == _Page.sizes
                      ? _sizes(_family!)
                      : _families(),
        ),
        if (!least) ...[const Divider(height: 1), _chosen(small: small)],
      ],
    );
  }

  Widget _families() {
    final prefs = _prefs!;
    final byMetal = <SectionMetal, List<SectionFamily>>{};
    for (final f in _catalogue!.families) {
      byMetal.putIfAbsent(f.metal, () => []).add(f);
    }
    int place(SectionFamily f) => (_shapeOrder.indexOf(f.shape) + 100) % 100;
    return ListView(
      key: const ValueKey('section-families'),
      children: [
        if (prefs.recent.isNotEmpty) ...[const SectionHeading('Recent'), _chips(prefs.recent, 'recent')],
        if (prefs.favourites.isNotEmpty) ...[const SectionHeading('Favourites'), _chips(prefs.favourites, 'favourite')],
        ..._mine(),
        for (final metal in SectionMetal.values)
          if (byMetal[metal] case final families?) ...[
            SectionHeading(metal.label),
            for (final f in [...families]..sort((a, b) => place(a) != place(b) ? place(a) - place(b) : a.name.compareTo(b.name)))
              ListTile(
                key: ValueKey('section-family-${f.id}'),
                dense: true,
                leading: ShapeIcon(f.shape),
                title: Text(f.name),
                subtitle: f.standard.isEmpty ? null : Text(f.standard),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => setState(() {
                  _family = f;
                  _page = _Page.sizes;
                }),
              ),
          ],
      ],
    );
  }

  Widget _chips(List<SectionChoice> choices, String kind) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final (i, c) in choices.indexed)
              ChoiceChip(
                key: ValueKey('section-$kind-$i'),
                label: Text(c.section.name),
                tooltip: [c.section.standard, c.material?.name ?? ''].where((s) => s.isNotEmpty).join(', '),
                selected: c == _choice,
                onSelected: (_) => _choose(c.section, material: c.material),
              ),
          ],
        ),
      );

  Widget _sizes(SectionFamily family) {
    final sizes = family.commonFirst;
    final common = sizes.where((s) => s.common).length;
    // With a word for the two only when there are both.
    final parted = common > 0 && common < sizes.length;
    return ListView.builder(
      key: ValueKey('section-sizes-${family.id}'),
      itemCount: sizes.length + (parted ? 2 : 0),
      itemBuilder: (context, i) {
        if (!parted) return _sizeRow(family, sizes[i]);
        if (i == 0) return const SectionHeading('Common');
        if (i == common + 1) return const SectionHeading('Other sizes');
        return _sizeRow(family, sizes[i <= common ? i - 1 : i - 2]);
      },
    );
  }

  Widget _sizeRow(SectionFamily family, SectionSize size, {bool withFamily = false}) {
    final section = family.sectionOf(size);
    return ListTile(
      key: ValueKey('section-size-${family.id}-${size.name}'),
      dense: true,
      leading: withFamily ? ShapeIcon(family.shape) : null,
      title: Text(size.name),
      subtitle: withFamily ? Text(family.name) : null,
      trailing: size.kgPerM == null ? null : Text('${mmText(size.kgPerM!)} kg/m'),
      selected: section == _section,
      selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
      selectedColor: Theme.of(context).colorScheme.onSecondaryContainer,
      onTap: () {
        FocusScope.of(context).unfocus();
        _choose(section);
      },
    );
  }

  Widget _found() {
    final hits = _catalogue!.search(_search.text);
    final words = searchForm(_search.text).split(' ');
    final mine = [
      for (final own in OwnSectionStore.all)
        if (words.every('${searchForm(own.name)} ${searchForm(ownSectionFamily)}'.contains)) own,
    ];
    if (hits.isEmpty && mine.isEmpty) {
      return const Center(
        child: Padding(padding: EdgeInsets.all(24), child: Text('No such size in the catalogue. "Type a size" makes one.')),
      );
    }
    return ListView.builder(
      key: const ValueKey('section-found'),
      itemCount: mine.length + hits.length,
      itemBuilder: (context, i) =>
          i < mine.length ? _ownRow(mine[i]) : _sizeRow(hits[i - mine.length].family, hits[i - mine.length].size, withFamily: true),
    );
  }

  Widget _typing() => ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
        children: [
          DropdownButtonFormField<String>(
            key: const ValueKey('section-shape'),
            isExpanded: true,
            initialValue: _shape,
            decoration: const InputDecoration(labelText: 'Shape', isDense: true),
            items: [
              for (final s in _shapeOrder)
                DropdownMenuItem(
                  value: s,
                  child: Row(children: [ShapeIcon(s), const SizedBox(width: 12), Flexible(child: Text(shapeNames[s]!, overflow: TextOverflow.ellipsis))]),
                ),
            ],
            onChanged: (s) => _setShape(s!),
          ),
          const SizedBox(height: 8),
          LayoutBuilder(
            builder: (context, room) => Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                for (final s in typedSizes[_shape]!)
                  SizedBox(
                    width: (room.maxWidth - 24) / 3,
                    child: TextField(
                      key: ValueKey('section-dim-${s.key}'),
                      controller: _field(s.key),
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      decoration: InputDecoration(labelText: s.label, suffixText: 'mm', errorText: _fieldError(s), isDense: true),
                      onChanged: (_) {
                        if (s.key == 'ro') _radiusTyped = true;
                        if (s.key == 't') _radiusFollows();
                        _typedNow();
                      },
                    ),
                  ),
              ],
            ),
          ),
        ],
      );

  /// The section that will be used: its drawing, its weight, its material.
  Widget _chosen({required bool small}) {
    final theme = Theme.of(context);
    final choice = _choice;
    final section = _section;
    final outline = _outline;
    final kg = _kgPerM;
    final walls = section == null ? '' : wallsText(section.dims);
    final favourite = choice != null && (_prefs?.isFavourite(choice) ?? false);
    final unchecked = section?.source == 'own' && (OwnSectionStore.byId(section!.key)?.aiUnchecked ?? false);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!small)
            SizedBox(
              height: 130,
              child: _outlineError != null
                  ? Center(
                      child: Text(_outlineError!,
                          key: const ValueKey('section-refused'),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: theme.colorScheme.error)))
                  : outline == null || section == null
                      ? null
                      : SectionDrawing(key: const ValueKey('section-drawing'), outline: outline, dims: section.dims, height: 130),
            )
          else if (_outlineError != null)
            Text(_outlineError!, style: TextStyle(color: theme.colorScheme.error)),
          if (section != null) ...[
            Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(section.name, key: const ValueKey('section-chosen'), style: theme.textTheme.titleSmall),
                  if (unchecked)
                    Text('Drawn by AI, not checked',
                        key: const ValueKey('section-unchecked'), style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
                  Text(
                    [
                      if (kg != null) '${kg.toStringAsFixed(2)} kg/m',
                      if (walls.isNotEmpty) walls,
                      if (section.standard.isNotEmpty) section.standard,
                    ].join('  ·  '),
                    key: const ValueKey('section-facts'),
                    style: theme.textTheme.bodySmall,
                  ),
                ]),
              ),
              IconButton(
                key: const ValueKey('section-favourite'),
                tooltip: favourite ? 'Not a favourite' : 'Favourite',
                icon: Icon(favourite ? Icons.star : Icons.star_border),
                onPressed: () async {
                  await _prefs?.setFavourite(choice!, !favourite);
                  if (mounted) setState(() {});
                },
              ),
            ]),
          ],
          const SizedBox(height: 4),
          Row(children: [
            Expanded(
              child: OutlinedButton(
                key: const ValueKey('section-material'),
                onPressed: () => unawaited(_pickMaterial()),
                child: Text(_material?.name ?? 'Material', overflow: TextOverflow.ellipsis),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton(
                key: const ValueKey('section-use'),
                onPressed: _canUse ? () => unawaited(_use()) : null,
                child: const Text('Use', overflow: TextOverflow.ellipsis),
              ),
            ),
          ]),
        ],
      ),
    );
  }
}

/// A shape of section as a small picture.
class ShapeIcon extends StatelessWidget {
  const ShapeIcon(this.shape, {super.key});

  final String shape;

  @override
  Widget build(BuildContext context) =>
      CustomPaint(size: const Size.square(22), painter: _ShapePainter(shape, Theme.of(context).colorScheme.onSurfaceVariant));
}

class _ShapePainter extends CustomPainter {
  _ShapePainter(this.shape, this.colour);

  final String shape;
  final Color colour;

  @override
  void paint(Canvas canvas, Size size) {
    final box = (Offset.zero & size).deflate(3);
    final stroke = Paint()
      ..color = colour
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4;
    final fill = Paint()..color = colour;
    void lines(List<Offset> points) => canvas.drawPath(Path()..addPolygon(points, false), stroke);
    switch (shape) {
      case 'tube_rect':
        canvas.drawRRect(RRect.fromRectAndRadius(box, const Radius.circular(3)), stroke);
      case 'tube_round':
        canvas.drawOval(box, stroke);
      case 'bar_round':
        canvas.drawOval(box.deflate(2), fill);
      case 'bar_rect':
        canvas.drawRect(Rect.fromCenter(center: box.center, width: box.width, height: 6), fill);
      case 'angle':
        lines([box.topLeft, box.bottomLeft, box.bottomRight]);
      case 'channel':
        lines([box.topRight, box.topLeft, box.bottomLeft, box.bottomRight]);
      case 'tee':
        lines([box.topLeft, box.topRight]);
        lines([box.topCenter, box.bottomCenter]);
      case 'own':
        // Any shape: an odd one.
        canvas.drawPath(
            Path()
              ..addPolygon([
                box.topLeft,
                box.topCenter,
                box.center,
                box.centerRight,
                box.bottomRight,
                box.bottomLeft,
              ], true),
            stroke);
      default:
        lines([box.topLeft, box.topRight]);
        lines([box.topCenter, box.bottomCenter]);
        lines([box.bottomLeft, box.bottomRight]);
    }
  }

  @override
  bool shouldRepaint(_ShapePainter old) => old.shape != shape || old.colour != colour;
}
