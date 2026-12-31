import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/materials/material.dart';
import 'package:didsa_cad_client/materials/material_seed_data.dart';
import 'package:didsa_cad_client/materials/material_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Not a real material: it stands for a built-in that a later version ships.
CadMaterial _newer(DateTime now) => CadMaterial(
      id: 'seed-test-only',
      name: 'Test only',
      category: 'Test',
      densityGCm3: 1,
      isBuiltIn: true,
      createdAt: now,
    );

List<CadMaterial> _withNewer(DateTime now) => [...buildSeedMaterials(now), _newer(now)];

/// What an install from before the note of offered built-ins has stored.
String _oldLibrary(List<CadMaterial> materials) => jsonEncode(materials.map((m) => m.toJson()).toList());

void main() {
  final now = DateTime(2026);

  setUp(() => MaterialStore.seedBuilder = _withNewer);
  tearDown(() => MaterialStore.seedBuilder = buildSeedMaterials);

  test('a new install has every built-in once, and keeps it that way', () async {
    SharedPreferences.setMockInitialValues({});
    await MaterialStore.load();
    await MaterialStore.load();
    expect(MaterialStore.all.map((m) => m.id), _withNewer(now).map((m) => m.id));
  });

  test('an old install gets the newer built-in once, and its edits stay', () async {
    final old = buildSeedMaterials(now);
    final edited = old.first.copyWith(name: 'My ABS', densityGCm3: 9);
    final own = CadMaterial(id: '123-4', name: 'Mine', category: 'Test', densityGCm3: 2, isBuiltIn: false, createdAt: now);
    SharedPreferences.setMockInitialValues({
      'material_library': _oldLibrary([edited, ...old.skip(1), own]),
    });
    await MaterialStore.load();
    await MaterialStore.load();
    expect(MaterialStore.all.map((m) => m.id), [...old.map((m) => m.id), '123-4', 'seed-test-only']);
    expect(MaterialStore.byId(edited.id)!.name, 'My ABS');
    expect(MaterialStore.byId(edited.id)!.densityGCm3, 9);
    expect(MaterialStore.byId('123-4')!.densityGCm3, 2);
  });

  test('a deleted built-in does not come back, an old one or a newer one', () async {
    final old = buildSeedMaterials(now);
    SharedPreferences.setMockInitialValues({'material_library': _oldLibrary(old.skip(1).toList())});
    await MaterialStore.load();
    expect(MaterialStore.byId(old.first.id), isNull);
    await MaterialStore.delete('seed-test-only');
    await MaterialStore.load();
    expect(MaterialStore.byId(old.first.id), isNull);
    expect(MaterialStore.byId('seed-test-only'), isNull);
  });

  test('a built-in deleted from a new install does not come back', () async {
    SharedPreferences.setMockInitialValues({});
    await MaterialStore.load();
    await MaterialStore.delete('seed-test-only');
    await MaterialStore.load();
    expect(MaterialStore.byId('seed-test-only'), isNull);
  });

  test('a built-in deleted after an unreadable library does not come back', () async {
    SharedPreferences.setMockInitialValues({'material_library': 'not json'});
    await MaterialStore.load();
    await MaterialStore.delete('seed-test-only');
    await MaterialStore.load();
    expect(MaterialStore.byId('seed-test-only'), isNull);
  });

  test('reset to defaults brings every built-in back, deleted ones too', () async {
    SharedPreferences.setMockInitialValues({});
    await MaterialStore.load();
    await MaterialStore.delete('seed-test-only');
    await MaterialStore.resetToDefaults();
    await MaterialStore.load();
    expect(MaterialStore.all.map((m) => m.id), _withNewer(now).map((m) => m.id));
  });

  test('the ids every install was first given are still built-ins', () {
    expect(buildSeedMaterials(now).map((m) => m.id).toSet().containsAll(firstSeedMaterialIds), isTrue);
  });

  test("the server's section materials are built-ins here, with the same name and density", () {
    // The server checks its answer against the same file (backend/tests/test_sections.py).
    final recorded = jsonDecode(File('../backend/tests/data/section_materials.json').readAsStringSync()) as List;
    final seeds = {for (final m in buildSeedMaterials(now)) m.id: m};
    expect(recorded, isNotEmpty);
    for (final entry in recorded.cast<Map<String, dynamic>>()) {
      final seed = seeds[entry['id']];
      expect(seed, isNotNull, reason: entry['id'] as String);
      expect(seed!.name, entry['name']);
      expect(seed.densityGCm3, (entry['density_g_cm3'] as num).toDouble());
    }
  });
}
