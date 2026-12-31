import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/document_api_client.dart' show MaterialAssignmentDto;
import 'fabrication_state.dart';

/// The family of every section the user drew.
const String ownSectionFamily = 'My sections';

/// A section the user drew, or had an AI draw, kept in the app for other parts. A fabrication takes a copy of it: deleting it here changes
/// no part.
@immutable
class OwnSection {
  const OwnSection({required this.id, required this.name, required this.material, required this.outline, this.aiUnchecked = false});

  factory OwnSection.fromJson(Map<String, dynamic> json) {
    final outline = json['outline'] as Map<String, dynamic>;
    final id = json['id'] as String, name = (json['name'] as String).trim();
    if (id.isEmpty || name.isEmpty || outline['loops'] is! List) throw const FormatException('Not a section');
    return OwnSection(
      id: id,
      name: name,
      material: json['material'] is Map<String, dynamic> ? MaterialAssignmentDto.fromJson(json['material'] as Map<String, dynamic>) : null,
      outline: outline,
      aiUnchecked: json['ai_unchecked'] == true,
    );
  }

  /// Also its key in a fabrication.
  final String id;
  final String name;
  final MaterialAssignmentDto? material;

  /// `loops` and `origin`, as the server made them.
  final Map<String, dynamic> outline;

  /// Drawn by an AI, and the user has not yet said that they have checked it.
  final bool aiUnchecked;

  SteelSection get section => SteelSection.of(
        key: id,
        family: ownSectionFamily,
        name: name,
        standard: null,
        shape: 'own',
        dims: const {},
        source: 'own',
        outline: outline,
      );

  SectionChoice get choice => SectionChoice(section, material);

  OwnSection copyWith({String? id, String? name, MaterialAssignmentDto? material, bool? aiUnchecked}) => OwnSection(
        id: id ?? this.id,
        name: name ?? this.name,
        material: material ?? this.material,
        outline: outline,
        aiUnchecked: aiUnchecked ?? this.aiUnchecked,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'material': material?.toJson(),
        'outline': outline,
        'ai_unchecked': aiUnchecked,
      };
}

/// The sections the user drew: one JSON list in the app's preferences, as `MaterialStore` keeps its library.
class OwnSectionStore {
  OwnSectionStore._();

  static const String prefKey = 'fabrication_own_sections';

  /// Where a library that could not be read is put aside, so that the next change does not write over it.
  static const String unreadKey = 'fabrication_own_sections_unread';

  static const String _fileFormat = 'didsa-sections';

  static List<OwnSection> _all = [];
  static final Random _random = Random();

  static List<OwnSection> get all => List.unmodifiable(_all);

  static OwnSection? byId(String id) => _all.where((s) => s.id == id).firstOrNull;

  static Future<List<OwnSection>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(prefKey);
    final read = <OwnSection>[];
    var lost = false;
    if (raw != null && raw.isNotEmpty) {
      try {
        for (final entry in jsonDecode(raw) as List) {
          try {
            read.add(OwnSection.fromJson(entry as Map<String, dynamic>));
          } catch (_) {
            lost = true;
          }
        }
      } catch (_) {
        lost = true;
      }
    }
    if (lost) await prefs.setString(unreadKey, raw!);
    _all = read;
    return all;
  }

  static Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefKey, jsonEncode([for (final s in _all) s.toJson()]));
  }

  static String _newId() => 'own-${DateTime.now().microsecondsSinceEpoch}-${_random.nextInt(1 << 31)}';

  /// [name], with a number after it when another section has it.
  static String freeName(String name, {String? of}) {
    final taken = {for (final s in _all) if (s.id != of) s.name};
    if (!taken.contains(name)) return name;
    var n = 2;
    while (taken.contains('$name $n')) {
      n++;
    }
    return '$name $n';
  }

  static Future<OwnSection> add({
    required String name,
    required MaterialAssignmentDto? material,
    required Map<String, dynamic> outline,
    bool aiUnchecked = false,
  }) async {
    final section = OwnSection(id: _newId(), name: freeName(name), material: material, outline: outline, aiUnchecked: aiUnchecked);
    _all = [..._all, section];
    await _persist();
    return section;
  }

  static Future<void> update(OwnSection section) async {
    _all = [for (final s in _all) if (s.id == section.id) section else s];
    await _persist();
  }

  static Future<void> delete(String id) async {
    _all = _all.where((s) => s.id != id).toList();
    await _persist();
  }

  /// [sections] as the text of a file.
  static String fileText(List<OwnSection> sections) => const JsonEncoder.withIndent(' ').convert({
        'format': _fileFormat,
        'version': 1,
        'sections': [for (final s in sections) s.toJson()],
      });

  /// The sections in the text of a file. Throws a [FormatException] with the reason in words.
  static List<OwnSection> readFile(String text) {
    const notOne = FormatException('This is not a file of sections.');
    final Object? read;
    try {
      read = jsonDecode(text);
    } on FormatException {
      throw notOne;
    }
    if (read is! Map || read['format'] != _fileFormat || read['sections'] is! List) throw notOne;
    if (read['version'] != 1) throw const FormatException('This file is from a newer version of the app.');
    try {
      return [for (final s in read['sections'] as List) OwnSection.fromJson(s as Map<String, dynamic>)];
    } catch (_) {
      throw const FormatException('A section in this file is damaged.');
    }
  }

  /// Takes [section] of a file into the library. False when the library has it already.
  static Future<bool> take(OwnSection section) async {
    bool same(OwnSection s) => sameJson(s.outline, section.outline) && (s.id == section.id || s.name == section.name);
    if (_all.any(same)) return false;
    // Another one under its id (changed since it was exported) is kept beside it.
    final id = byId(section.id) == null ? section.id : _newId();
    _all = [..._all, section.copyWith(id: id, name: freeName(section.name))];
    await _persist();
    return true;
  }
}
