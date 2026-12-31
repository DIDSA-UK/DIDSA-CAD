/// Keeping a drawn section: it is shown with its sizes, given a name and a material, and put in "My sections".
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../api/document_api_client.dart' show MaterialAssignmentDto;
import '../api/fabrication_api.dart';
import '../api/sketch_api_client.dart' show ApiException;
import '../layout/adaptive_sheet.dart';
import '../materials/material_store.dart';
import 'own_sections.dart';
import 'section_catalogue.dart';
import 'section_drawing.dart';

/// A heading in a list of sections or materials.
class SectionHeading extends StatelessWidget {
  const SectionHeading(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Text(text, style: Theme.of(context).textTheme.labelLarge?.copyWith(color: Theme.of(context).colorScheme.primary)),
      );
}

/// Asks for a material: those of [sold] under [heading], then the rest of the library.
Future<MaterialAssignmentDto?> pickSectionMaterial(
  BuildContext context, {
  required List<MaterialAssignmentDto> sold,
  required String heading,
  String? selected,
}) {
  final soldIds = {for (final m in sold) m.materialId};
  final library = [
    for (final m in MaterialStore.all)
      if (!soldIds.contains(m.id)) MaterialAssignmentDto(materialId: m.id, name: m.name, densityGCm3: m.densityGCm3),
  ];
  return showAdaptiveSheet<MaterialAssignmentDto>(
    context: context,
    isScrollControlled: true,
    builder: (context) {
      Widget row(MaterialAssignmentDto m) => ListTile(
            key: ValueKey('section-material-${m.materialId}'),
            title: Text(m.name),
            trailing: m.materialId == selected ? const Icon(Icons.check) : null,
            subtitle: Text('${mmText(m.densityGCm3)} g/cm³'),
            onTap: () => Navigator.of(context).pop(m),
          );
      return ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.7),
        child: ListView(
          shrinkWrap: true,
          children: [
            SectionHeading(heading),
            for (final m in sold) row(m),
            if (library.isNotEmpty) const SectionHeading('Material library'),
            for (final m in library) row(m),
          ],
        ),
      );
    },
  );
}

/// The material a new section of the user's starts with: that of the everyday steel tube.
MaterialAssignmentDto? usualMaterial(SectionCatalogue? catalogue) {
  final tube = catalogue?.family('shs_cold') ?? catalogue?.families.firstOrNull;
  return (tube == null ? null : catalogue!.materialsOf(tube).firstOrNull) ?? catalogue?.materials.values.firstOrNull;
}

/// The sizes of a drawn section in words, one kind to a line: the drawing alone shows only its height and width.
List<String> outlineSizes(SectionOutline outline) {
  final straight = <String>[], radii = <String>[], round = <String>[];
  String? whole;
  for (final (i, loop) in outline.loops.indexed) {
    final circle = _circleOf(loop);
    if (circle != null) {
      if (i == 0) {
        whole = mmText(circle * 2);
      } else {
        round.add('Ø ${mmText(circle * 2)}');
      }
      continue;
    }
    for (final side in loop) {
      if (side.mid == null) {
        straight.add(mmText((side.end - side.start).length));
      } else if (_centre(side.start, side.mid!, side.end) case final centre?) {
        radii.add('R ${mmText(centre.distanceTo(side.start))}');
      }
    }
  }
  final a = outline.anchors;
  final box = a['1'] != null && a['3'] != null && a['7'] != null
      ? '${mmText((a['3']!.x - a['1']!.x).abs())} wide, ${mmText((a['1']!.y - a['7']!.y).abs())} high'
      : null;
  return [
    if (whole != null) 'Round, Ø $whole' else if (box != null) 'Overall $box',
    if (straight.isNotEmpty) 'Straight sides: ${_counted(straight)}',
    if (radii.isNotEmpty) 'Curves: ${_counted(radii)}',
    if (round.isNotEmpty) 'Round holes: ${_counted(round)}',
    if (outline.loops.length - 1 - round.length case final other when other > 0) 'Other holes: $other',
  ];
}

/// "8 (×4), 40": each once with how often, the largest number first, and not without end.
String _counted(List<String> sizes, {int most = 12}) {
  final count = <String, int>{};
  for (final s in sizes) {
    count[s] = (count[s] ?? 0) + 1;
  }
  double number(String s) => double.tryParse(s.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
  final each = count.keys.toList()..sort((a, b) => number(b).compareTo(number(a)));
  return [
    for (final s in each.take(most)) count[s]! > 1 ? '$s (×${count[s]})' : s,
    if (each.length > most) 'and ${each.length - most} more',
  ].join(', ');
}

vm.Vector2? _centre(vm.Vector2 start, vm.Vector2 mid, vm.Vector2 end) {
  final a = mid - start, b = end - start;
  final d = 2 * (a.x * b.y - a.y * b.x);
  if (d.abs() < 1e-9) return null;
  return start + vm.Vector2(b.y * a.length2 - a.y * b.length2, a.x * b.length2 - b.x * a.length2) / d;
}

/// The radius of [loop] when it is one circle, in however many arcs.
double? _circleOf(List<({vm.Vector2 start, vm.Vector2 end, vm.Vector2? mid})> loop) {
  vm.Vector2? centre;
  var radius = 0.0;
  for (final side in loop) {
    if (side.mid == null) return null;
    final c = _centre(side.start, side.mid!, side.end);
    if (c == null) return null;
    final r = c.distanceTo(side.start);
    if (centre == null) {
      (centre, radius) = (c, r);
    } else if (c.distanceTo(centre) > math.max(0.001, radius * 1e-4) || (r - radius).abs() > math.max(0.001, radius * 1e-4)) {
      return null;
    }
  }
  return centre == null ? null : radius;
}

/// Shows a section that was made from a sketch or by an AI, and keeps it in "My sections" when the user says so; or changes the name and
/// material of one that is [existing] there. Null when the user says no.
///
/// [aiDrawn]: it stays marked as drawn by AI until the user says that they have checked its sizes. [notes] is what the AI said about it.
Future<OwnSection?> showKeepSection(
  BuildContext context, {
  required FabricationApi api,
  SectionOutline? outline,
  OwnSection? existing,
  String name = 'Section',
  String notes = '',
  bool aiDrawn = false,
}) =>
    showDialog<OwnSection>(
      context: context,
      // A tap beside it must not throw a drawn section away.
      barrierDismissible: false,
      builder: (_) => _KeepSection(api: api, outline: outline, existing: existing, name: name, notes: notes, aiDrawn: aiDrawn),
    );

class _KeepSection extends StatefulWidget {
  const _KeepSection({
    required this.api,
    required this.outline,
    required this.existing,
    required this.name,
    required this.notes,
    required this.aiDrawn,
  });

  final FabricationApi api;
  final SectionOutline? outline;
  final OwnSection? existing;
  final String name;
  final String notes;
  final bool aiDrawn;

  @override
  State<_KeepSection> createState() => _KeepSectionState();
}

class _KeepSectionState extends State<_KeepSection> {
  late final TextEditingController _name = TextEditingController(text: widget.existing?.name ?? widget.name);
  late MaterialAssignmentDto? _material = widget.existing?.material;
  SectionCatalogue? _catalogue;
  bool _ready = false;
  bool _checked = false;
  bool _keeping = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    // The library first: a new name must not be one that is taken.
    await Future.wait([OwnSectionStore.load(), MaterialStore.load()]);
    try {
      _catalogue = await widget.api.sections();
    } on ApiException {
      // The material library will do.
    }
    if (!mounted) return;
    if (widget.existing == null) _name.text = OwnSectionStore.freeName(_name.text.trim());
    setState(() {
      _material ??= usualMaterial(_catalogue);
      _ready = true;
    });
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _pick() async {
    final sold = _catalogue?.materials.values.toList() ?? const <MaterialAssignmentDto>[];
    final picked = await pickSectionMaterial(context, sold: sold, heading: 'Usual for sections', selected: _material?.materialId);
    if (picked != null && mounted) setState(() => _material = picked);
  }

  Future<void> _keep() async {
    if (_keeping) return;
    _keeping = true;
    final name = _name.text.trim();
    final OwnSection kept;
    final existing = widget.existing;
    if (existing != null) {
      kept = existing.copyWith(name: OwnSectionStore.freeName(name, of: existing.id), material: _material);
      await OwnSectionStore.update(kept);
    } else {
      kept = await OwnSectionStore.add(name: name, material: _material, outline: widget.outline!.own!, aiUnchecked: widget.aiDrawn && !_checked);
    }
    if (mounted) Navigator.of(context).pop(kept);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final outline = widget.outline;
    final kg = outline == null ? null : outline.kgPerMSteel * (_material?.densityGCm3 ?? 7.85) / 7.85;
    return AlertDialog(
      title: Text(widget.existing != null ? 'Name and material' : 'Keep this section?'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (outline != null) ...[
                SectionDrawing(key: const ValueKey('keep-drawing'), outline: outline, dims: const {}, height: 180),
                const SizedBox(height: 4),
                Text(
                  [...outlineSizes(outline), '${kg!.toStringAsFixed(2)} kg/m', 'Sizes in mm.'].join('\n'),
                  key: const ValueKey('keep-sizes'),
                  style: theme.textTheme.bodySmall,
                ),
              ],
              if (widget.notes.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(widget.notes, key: const ValueKey('keep-notes'), style: theme.textTheme.bodySmall),
              ],
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('keep-name'),
                controller: _name,
                decoration: const InputDecoration(labelText: 'Name', isDense: true, border: OutlineInputBorder()),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                key: const ValueKey('keep-material'),
                onPressed: _ready ? () => unawaited(_pick()) : null,
                child: Text(_material?.name ?? 'Material', overflow: TextOverflow.ellipsis),
              ),
              if (widget.aiDrawn) ...[
                const SizedBox(height: 4),
                CheckboxListTile(
                  key: const ValueKey('keep-checked'),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('I have checked every size'),
                  subtitle: const Text('Until then it is marked as drawn by AI.'),
                  value: _checked,
                  onChanged: (v) => setState(() => _checked = v ?? false),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(key: const ValueKey('keep-no'), onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey('keep-yes'),
          onPressed: _ready && _name.text.trim().isNotEmpty ? () => unawaited(_keep()) : null,
          child: const Text('Keep'),
        ),
      ],
    );
  }
}
