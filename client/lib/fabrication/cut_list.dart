import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'section_drawing.dart' show mmText;

double _mm(Object? v) => (v as num?)?.toDouble() ?? 0;

/// What the cut list and its bars both say of a piece: `SHS 50x50x3`, `EN 10219-2`, `S235JRH Steel`.
typedef CutOf = ({String section, String standard, String material});

CutOf _of(Map<String, dynamic> json) => (
      section: json['section'] as String? ?? '',
      standard: json['standard'] as String? ?? '',
      material: json['material'] as String? ?? '',
    );

/// Pieces that are all the same.
@immutable
class CutItem {
  const CutItem({
    required this.number,
    required this.quantity,
    required this.of,
    required this.lengthMm,
    required this.ends,
    required this.massEachKg,
    required this.massTotalKg,
    required this.bodyIds,
    required this.handed,
  });

  factory CutItem.fromJson(Map<String, dynamic> json) => CutItem(
        number: json['item'] as int,
        quantity: json['quantity'] as int,
        of: _of(json),
        lengthMm: _mm(json['length_mm']),
        ends: [
          for (final e in (json['ends'] as List?) ?? const []) (cut: (e as Map)['cut'] as String? ?? 'square', angleDeg: _mm(e['angle_deg'])),
        ],
        massEachKg: (json['mass_each_kg'] as num?)?.toDouble(),
        massTotalKg: (json['mass_total_kg'] as num?)?.toDouble(),
        bodyIds: [for (final id in (json['body_ids'] as List?) ?? const []) id as String],
        handed: json['handed'] as bool? ?? false,
      );

  final int number;
  final int quantity;
  final CutOf of;
  final double lengthMm;
  final List<({String cut, double angleDeg})> ends;

  /// Null without a material.
  final double? massEachKg;
  final double? massTotalKg;
  final List<String> bodyIds;

  /// There is a mirror image of it, too: it is not to be mistaken for that one.
  final bool handed;

  /// "square", "45° mitre"; the angle is how far the cut is from square.
  static String endWords(({String cut, double angleDeg}) end) {
    if (end.cut == 'square') return 'square';
    final several = end.cut == 'compound', words = several ? 'several cuts' : end.cut;
    return end.angleDeg < 0.05 ? words : '${end.angleDeg.toStringAsFixed(1).replaceFirst('.0', '')}°${several ? ',' : ''} $words';
  }

  /// Both ends in words, once if they are cut alike.
  String get endsWords {
    final words = [for (final e in ends) endWords(e)];
    return words.toSet().length == 1 ? 'both ends ${words.first}' : words.join(' / ');
  }
}

/// Bars that are all sawn alike.
@immutable
class CutBar {
  const CutBar({required this.of, required this.stockMm, required this.quantity, required this.pieces, required this.offcutMm});

  factory CutBar.fromJson(Map<String, dynamic> json) => CutBar(
        of: _of(json),
        stockMm: _mm(json['stock_mm']),
        quantity: json['quantity'] as int,
        pieces: [for (final p in json['pieces'] as List) (item: (p as Map)['item'] as int, lengthMm: _mm(p['length_mm']))],
        offcutMm: _mm(json['offcut_mm']),
      );

  final CutOf of;
  final double stockMm;
  final int quantity;
  final List<({int item, double lengthMm})> pieces;

  /// What is left of each.
  final double offcutMm;
}

/// What `POST /document/parts/{id}/cut-list` answers.
@immutable
class CutList {
  const CutList({
    required this.items,
    required this.bars,
    required this.tooLong,
    required this.massKg,
    required this.lengthMm,
    required this.barCount,
    required this.leastBars,
    required this.notCounted,
  });

  factory CutList.fromJson(Map<String, dynamic> json) {
    final totals = json['totals'] as Map<String, dynamic>;
    return CutList(
      items: [for (final i in json['items'] as List) CutItem.fromJson(i as Map<String, dynamic>)],
      bars: [for (final b in json['bars'] as List) CutBar.fromJson(b as Map<String, dynamic>)],
      tooLong: [
        for (final t in (json['too_long'] as List?) ?? const [])
          (item: (t as Map<String, dynamic>)['item'] as int, quantity: t['quantity'] as int, of: _of(t), lengthMm: _mm(t['length_mm'])),
      ],
      massKg: (totals['mass_kg'] as num?)?.toDouble(),
      lengthMm: _mm(totals['length_mm']),
      barCount: totals['bars'] as int,
      leastBars: totals['least_bars'] as int,
      notCounted: {for (final n in (json['not_counted'] as List?) ?? const []) (n as Map)['feature_id'] as String: n['count'] as int},
    );
  }

  final List<CutItem> items;
  final List<CutBar> bars;

  /// Pieces longer than any bar of their section.
  final List<({int item, int quantity, CutOf of, double lengthMm})> tooLong;

  /// Null when a piece has no material.
  final double? massKg;
  final double lengthMm;
  final int barCount;

  /// Fewer bars cannot do.
  final int leastBars;

  /// Copies that were joined with something else, by the feature that made them.
  final Map<String, int> notCounted;

  int get pieceCount => items.fold(0, (sum, i) => sum + i.quantity);

  /// The item that [bodyId] is one of. A body that a later cut made of a member (`<feature>#<member>#0`) is still that member.
  CutItem? itemOf(String bodyId) {
    for (final i in items) {
      if (i.bodyIds.contains(bodyId)) return i;
    }
    final whole = bodyId.split('#').take(2).join('#');
    return items.where((i) => i.bodyIds.any((id) => id.split('#').take(2).join('#') == whole)).firstOrNull;
  }
}

/// How bars are bought and sawn: kept in the app's preferences, for every part.
@immutable
class BuyingSettings {
  const BuyingSettings({this.stockMm = 6000, this.bySection = const {}, this.kerfMm = 3, this.trimMm = 0});

  static const String key = 'fabrication_buying';

  /// The most lengths of one section that the server takes.
  static const int mostLengths = 20;

  /// The most the server takes; a bar and its lengths have [mostStockMm].
  static const double mostStockMm = 1e6, mostKerfMm = 100, mostTrimMm = 1e4;

  /// The length of a bar of any section that has none of its own in [bySection].
  final double stockMm;
  final Map<String, List<double>> bySection;

  /// What one cut of the saw takes.
  final double kerfMm;

  /// What is cut off each end of a bar first.
  final double trimMm;

  static Future<BuyingSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    // One the server refuses would keep the whole list away.
    double? within(Object? stored, double most) => stored is num && stored >= 0 && stored <= most ? stored.toDouble() : null;
    try {
      final json = jsonDecode(prefs.getString(key) ?? '{}') as Map<String, dynamic>;
      return BuyingSettings(
        stockMm: within(json['stock_mm'], mostStockMm) ?? 6000,
        bySection: {
          for (final e in ((json['by_section'] as Map?) ?? const {}).entries)
            e.key as String: [for (final l in e.value as List) (l as num).toDouble()],
        },
        kerfMm: within(json['kerf_mm'], mostKerfMm) ?? 3,
        trimMm: within(json['trim_mm'], mostTrimMm) ?? 0,
      );
    } catch (_) {
      return const BuyingSettings(); // Damaged, or of another version.
    }
  }

  Future<void> save() async => (await SharedPreferences.getInstance()).setString(key, jsonEncode(toJson()));

  Map<String, dynamic> toJson() => {'stock_mm': stockMm, 'by_section': bySection, 'kerf_mm': kerfMm, 'trim_mm': trimMm};

  List<double> lengthsOf(String section) => bySection[section] ?? [stockMm];

  BuyingSettings copyWith({double? stockMm, double? kerfMm, double? trimMm}) => BuyingSettings(
      stockMm: stockMm ?? this.stockMm, bySection: bySection, kerfMm: kerfMm ?? this.kerfMm, trimMm: trimMm ?? this.trimMm);

  /// [lengths] for [section]; none, or only the usual one, takes its own away.
  BuyingSettings withLengths(String section, List<double> lengths) {
    final usual = lengths.isEmpty || listEquals(lengths, [stockMm]);
    return BuyingSettings(
      stockMm: stockMm,
      bySection: {for (final e in bySection.entries) if (e.key != section) e.key: e.value, if (!usual) section: lengths},
      kerfMm: kerfMm,
      trimMm: trimMm,
    );
  }

  /// "6100, 7500" as lengths, short to long; null when it is none. A decimal comma has no space after it.
  static List<double>? readLengths(String text) {
    final words = text.split(RegExp(r'[;\s]+|,(?!\d)|,(?=\d{3})')).where((w) => w.isNotEmpty);
    final lengths = <double>{};
    for (final w in words) {
      final v = double.tryParse(w.replaceAll(',', '.'));
      if (v == null || !v.isFinite || v <= 0 || v > mostStockMm) return null;
      lengths.add(v);
    }
    return lengths.length > mostLengths ? null : (lengths.toList()..sort());
  }

  static String lengthsText(List<double> lengths) => lengths.map(mmText).join(', ');
}
