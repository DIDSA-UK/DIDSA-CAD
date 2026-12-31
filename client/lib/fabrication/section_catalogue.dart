import 'package:flutter/foundation.dart';

import '../api/document_api_client.dart' show MaterialAssignmentDto;
import 'fabrication_state.dart';

/// One size of a [SectionFamily].
@immutable
class SectionSize {
  const SectionSize({required this.name, required this.dims, required this.kgPerM, required this.common});

  factory SectionSize.fromJson(Map<String, dynamic> json) => SectionSize(
        name: json['name'] as String,
        dims: {for (final e in (json['dims'] as Map).entries) e.key as String: (e.value as num).toDouble()},
        kgPerM: (json['kg_m'] as num?)?.toDouble(),
        common: json['common'] as bool? ?? false,
      );

  final String name;
  final Map<String, double> dims;
  final double? kgPerM;
  final bool common;
}

/// Sections of one kind, made to one standard.
@immutable
class SectionFamily {
  const SectionFamily({
    required this.id,
    required this.name,
    required this.region,
    required this.standard,
    required this.source,
    required this.shape,
    required this.materialIds,
    required this.sizes,
  });

  factory SectionFamily.fromJson(Map<String, dynamic> json) => SectionFamily(
        id: json['id'] as String,
        name: json['name'] as String,
        region: json['region'] as String? ?? '',
        standard: json['standard'] as String? ?? '',
        source: json['source'] as String? ?? '',
        shape: json['shape'] as String,
        materialIds: [for (final id in (json['materials'] as List?) ?? const []) id as String],
        sizes: [for (final s in (json['sizes'] as List?) ?? const []) SectionSize.fromJson(s as Map<String, dynamic>)],
      );

  final String id;
  final String name;
  final String region;
  final String standard;
  final String source;
  final String shape;

  /// What it is sold in, the usual one first.
  final List<String> materialIds;
  final List<SectionSize> sizes;

  SectionMetal get metal {
    final usual = materialIds.firstOrNull ?? '';
    return usual.contains('stainless')
        ? SectionMetal.stainless
        : usual.contains('alumin')
            ? SectionMetal.aluminium
            : SectionMetal.steel;
  }

  /// The common sizes, then the others. Some families have no size that is more common than another.
  List<SectionSize> get commonFirst => [...sizes.where((s) => s.common), ...sizes.where((s) => !s.common)];

  SteelSection sectionOf(SectionSize size) =>
      SteelSection.of(key: size.name, family: id, name: size.name, standard: standard, shape: shape, dims: size.dims);
}

/// In the order they are offered.
enum SectionMetal {
  steel('Steel'),
  stainless('Stainless steel'),
  aluminium('Aluminium');

  const SectionMetal(this.label);
  final String label;
}

/// A size that a search found.
typedef SectionHit = ({SectionFamily family, SectionSize size});

/// What `GET /document/sections` lists.
class SectionCatalogue {
  SectionCatalogue({required this.families, required this.materials});

  factory SectionCatalogue.fromJson(Map<String, dynamic> json) => SectionCatalogue(
        families: [for (final f in json['families'] as List) SectionFamily.fromJson(f as Map<String, dynamic>)],
        materials: {
          for (final m in (json['materials'] as List?) ?? const [])
            (m as Map<String, dynamic>)['id'] as String: MaterialAssignmentDto(
              materialId: m['id'] as String,
              name: m['name'] as String,
              densityGCm3: (m['density_g_cm3'] as num).toDouble(),
            ),
        },
      );

  final List<SectionFamily> families;
  final Map<String, MaterialAssignmentDto> materials;

  SectionFamily? family(String id) => families.where((f) => f.id == id).firstOrNull;

  List<MaterialAssignmentDto> materialsOf(SectionFamily family) => [for (final id in family.materialIds) if (materials[id] case final m?) m];

  /// The size [section] is of the catalogue, unless it was typed or has been changed since.
  SectionSize? sizeOf(SteelSection section) {
    if (section.source != 'catalogue') return null;
    return family(section.family)?.sizes.where((s) => s.name == section.name && mapEquals(s.dims, section.dims)).firstOrNull;
  }

  late final List<({SectionHit hit, String name, String all})> _index = [
    for (final metal in SectionMetal.values)
      for (final f in families)
        if (f.metal == metal)
          for (final s in f.sizes)
            (hit: (family: f, size: s), name: searchForm(s.name), all: '${searchForm(s.name)} ${searchForm('${f.name} ${f.standard}')}'),
  ];

  /// Sizes that have every word of [text]: "50x50x3", "50 x 50 x 3", "shs 50x3", "ipe 200", "stainless 40x40". Those that begin with the
  /// numbers typed come first, then the common ones, and among equals steel.
  List<SectionHit> search(String text, {int most = 100}) {
    final words = searchForm(text).split(' ').where((w) => w.isNotEmpty).toList();
    if (words.isEmpty) return const [];
    final ranked = <(int, int, SectionHit)>[];
    for (final (i, e) in _index.indexed) {
      if (!words.every(e.all.contains)) continue;
      final nameWords = e.name.split(' ');
      var rank = e.hit.size.common ? 0 : 1;
      for (final w in words) {
        if (!nameWords.contains(w)) rank += nameWords.any((n) => n.startsWith(w)) ? 2 : 4;
      }
      ranked.add((rank, i, e.hit));
    }
    ranked.sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
    return [for (final r in ranked.take(most)) r.$3];
  }
}

/// [text] as the search compares it: small letters, one kind of ×, none of the spaces round it, a point for a decimal comma, no `.0`.
String searchForm(String text) => text
    .toLowerCase()
    .replaceAll('×', 'x')
    .replaceAll('"', '')
    .replaceAllMapped(RegExp(r'(\d),(\d)'), (m) => '${m[1]}.${m[2]}')
    .replaceAllMapped(RegExp(r'(\d)\.0+(?!\d)'), (m) => m[1]!)
    .replaceAllMapped(RegExp(r'(\d)\s*[x*]\s*(?=\d)'), (m) => '${m[1]}x')
    .replaceAllMapped(RegExp(r'([a-z])(?=\d)'), (m) => m[1] == 'x' ? 'x' : '${m[1]} ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();
