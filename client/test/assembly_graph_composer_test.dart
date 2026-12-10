import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/assembly/assembly_graph_composer.dart';
import 'package:didsa_cad_client/storage/file_cache.dart';
import 'package:didsa_cad_client/storage/file_handle.dart';
import 'package:didsa_cad_client/storage/project_root.dart';
import 'package:didsa_cad_client/storage/storage_service.dart';

/// An in-memory `StorageService` standing in for real file I/O - the same
/// "inject the real dependency, substitute a fake for tests" convention
/// this codebase already uses (e.g. `PartScreen`'s injectable `documentApi`),
/// applied here since `AssemblyGraphComposer` only ever talks to
/// `StorageService`'s abstract interface, never a concrete platform
/// implementation.
class _FakeStorageService with FileByFileCommit implements StorageService {
  final Map<String, Uint8List> _files = {};
  final Set<String> _unreadable = {};

  void put(String relativePath, Map<String, dynamic> payload) {
    _files[relativePath] = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
  }

  void makeUnreadable(String relativePath) => _unreadable.add(relativePath);

  /// A file whose bytes are [text] as they are (valid JSON of another shape, or not JSON).
  void putText(String relativePath, String text) {
    _files[relativePath] = Uint8List.fromList(utf8.encode(text));
  }

  @override
  Future<ProjectRoot> pickOrCreateProjectRoot({String suggestedName = 'didsa/projects'}) =>
      throw UnimplementedError();

  @override
  Future<ProjectRoot?> lastUsedProjectRoot() => throw UnimplementedError();

  @override
  Future<FileHandle?> resolve(ProjectRoot root, String relativePath) async {
    if (!_files.containsKey(relativePath)) return null;
    return DesktopFileHandle(root: root as DesktopProjectRoot, relativePath: relativePath, path: relativePath);
  }

  @override
  Future<Uint8List> readFile(FileHandle handle) async {
    if (_unreadable.contains(handle.relativePath) || !_files.containsKey(handle.relativePath)) {
      throw StorageException('Failed to read ${handle.relativePath}');
    }
    return _files[handle.relativePath]!;
  }

  @override
  Future<FileHandle> writeFile(ProjectRoot root, String relativePath, Uint8List bytes, {int? baseVersion}) async {
    _files[relativePath] = bytes;
    return DesktopFileHandle(root: root as DesktopProjectRoot, relativePath: relativePath, path: relativePath);
  }

  @override
  Future<DateTime?> lastModified(FileHandle handle) async => DateTime(2026, 1, 1);

  @override
  Future<bool> exists(FileHandle handle) async => _files.containsKey(handle.relativePath);

  @override
  Future<List<String>> listFiles(ProjectRoot root, {String? extensionFilter}) async => _files.keys.toList();

  @override
  Future<FileHandle> renameFile(ProjectRoot root, String relativePath, String newFileName) =>
      throw UnimplementedError();
}

Map<String, dynamic> _singlePartPayload({
  required String id,
  required String name,
  List<Map<String, dynamic>> occurrences = const [],
}) {
  return {
    'schema_version': 2,
    'document': {
      'id': 'doc-$id',
      'root_part_id': id,
      'parts': [
        {
          'id': id,
          'name': name,
          'features': [],
          'occurrences': occurrences,
          'mates': [],
        },
      ],
    },
    'sketches': [],
  };
}

Map<String, dynamic> _occurrence(String id, String externalRef) => {
  'id': id,
  'external_ref': externalRef,
  'name_override': null,
  'transform': {
    'translation': [0.0, 0.0, 0.0],
    'rotation_axis': [0.0, 0.0, 1.0],
    'rotation_angle_degrees': 0.0,
  },
  'suppressed': false,
  'hidden': false,
};

void main() {
  late _FakeStorageService storage;
  late AssemblyGraphComposer composer;
  late DesktopProjectRoot root;

  setUp(() {
    storage = _FakeStorageService();
    final tempDir = Directory.systemTemp.createTempSync('didsa_composer_test_');
    composer = AssemblyGraphComposer(storageService: storage, fileCache: FileCache(cacheDirectory: tempDir));
    root = const DesktopProjectRoot('/fake/project');
  });

  test('a root file with no occurrences composes to just itself', () async {
    storage.put('top.didsa', _singlePartPayload(id: 'part-top', name: 'Top'));

    final result = await composer.compose(root, 'top.didsa');

    expect(result.rootPartId, 'part-top');
    final parts = result.documentPayload['document']['parts'] as List;
    expect(parts, hasLength(1));
    expect(result.relativePathByPartId, {'part-top': 'top.didsa'});
    expect(result.staleRelativePaths, isEmpty);
  });

  test('an occurrence gets resolved_part_id set to its target file\'s own id', () async {
    storage.put('bolt.didsa', _singlePartPayload(id: 'part-bolt', name: 'Bolt'));
    storage.put(
      'top.didsa',
      _singlePartPayload(id: 'part-top', name: 'Top', occurrences: [_occurrence('occ-1', 'bolt.didsa')]),
    );

    final result = await composer.compose(root, 'top.didsa');

    final parts = (result.documentPayload['document']['parts'] as List).cast<Map<String, dynamic>>();
    expect(parts, hasLength(2));
    final topPart = parts.firstWhere((p) => p['id'] == 'part-top');
    final occurrence = (topPart['occurrences'] as List).single as Map<String, dynamic>;
    expect(occurrence['resolved_part_id'], 'part-bolt');
    expect(occurrence['external_ref'], 'bolt.didsa');
  });

  test('the same file referenced by two occurrences is deduplicated, not read/included twice', () async {
    storage.put('washer.didsa', _singlePartPayload(id: 'part-washer', name: 'Washer'));
    storage.put(
      'plate.didsa',
      _singlePartPayload(
        id: 'part-plate',
        name: 'Plate',
        occurrences: [_occurrence('occ-1', 'washer.didsa'), _occurrence('occ-2', 'washer.didsa')],
      ),
    );

    final result = await composer.compose(root, 'plate.didsa');

    final parts = (result.documentPayload['document']['parts'] as List).cast<Map<String, dynamic>>();
    expect(parts, hasLength(2)); // plate + washer, not plate + washer + washer
    expect(parts.where((p) => p['id'] == 'part-washer'), hasLength(1));
  });

  test('a direct cycle (A references B references A) throws AssemblyGraphCycleException', () async {
    storage.put('a.didsa', _singlePartPayload(id: 'part-a', name: 'A', occurrences: [_occurrence('occ-b', 'b.didsa')]));
    storage.put('b.didsa', _singlePartPayload(id: 'part-b', name: 'B', occurrences: [_occurrence('occ-a', 'a.didsa')]));

    expect(() => composer.compose(root, 'a.didsa'), throwsA(isA<AssemblyGraphCycleException>()));
  });

  test('a self-referencing file throws AssemblyGraphCycleException', () async {
    storage.put(
      'self.didsa',
      _singlePartPayload(id: 'part-self', name: 'Self', occurrences: [_occurrence('occ-self', 'self.didsa')]),
    );

    expect(() => composer.compose(root, 'self.didsa'), throwsA(isA<AssemblyGraphCycleException>()));
  });

  test('a missing referenced file leaves that occurrence unresolved rather than failing the whole compose', () async {
    storage.put(
      'top.didsa',
      _singlePartPayload(id: 'part-top', name: 'Top', occurrences: [_occurrence('occ-1', 'missing.didsa')]),
    );

    final result = await composer.compose(root, 'top.didsa');

    final parts = (result.documentPayload['document']['parts'] as List).cast<Map<String, dynamic>>();
    expect(parts, hasLength(1));
    final occurrence = (parts.single['occurrences'] as List).single as Map<String, dynamic>;
    expect(occurrence.containsKey('resolved_part_id'), isFalse);
  });

  test('a root file that cannot be read at all throws StorageException', () async {
    expect(() => composer.compose(root, 'does-not-exist.didsa'), throwsA(isA<StorageException>()));
  });

  test('an unreadable-but-cached child file falls back to the cache and is marked stale', () async {
    storage.put('bolt.didsa', _singlePartPayload(id: 'part-bolt', name: 'Bolt'));
    storage.put(
      'top.didsa',
      _singlePartPayload(id: 'part-top', name: 'Top', occurrences: [_occurrence('occ-1', 'bolt.didsa')]),
    );

    // First compose succeeds and warms the cache for bolt.didsa.
    await composer.compose(root, 'top.didsa');

    // Now bolt.didsa becomes unreadable live - the second compose should
    // fall back to the cached snapshot and flag it stale.
    storage.makeUnreadable('bolt.didsa');

    final result = await composer.compose(root, 'top.didsa');

    expect(result.staleRelativePaths, contains('bolt.didsa'));
    final parts = (result.documentPayload['document']['parts'] as List).cast<Map<String, dynamic>>();
    expect(parts.any((p) => p['id'] == 'part-bolt'), isTrue);
  });

  test('a three-level nested chain resolves every level', () async {
    storage.put('leaf.didsa', _singlePartPayload(id: 'part-leaf', name: 'Leaf'));
    storage.put(
      'sub.didsa',
      _singlePartPayload(id: 'part-sub', name: 'Sub', occurrences: [_occurrence('occ-leaf', 'leaf.didsa')]),
    );
    storage.put(
      'top.didsa',
      _singlePartPayload(id: 'part-top', name: 'Top', occurrences: [_occurrence('occ-sub', 'sub.didsa')]),
    );

    final result = await composer.compose(root, 'top.didsa');

    final parts = (result.documentPayload['document']['parts'] as List).cast<Map<String, dynamic>>();
    expect(parts.map((p) => p['id']).toSet(), {'part-top', 'part-sub', 'part-leaf'});
    expect(result.rootPartId, 'part-top');
  });

  test('the root file\'s client-only extras are carried out; a child\'s are not', () async {
    storage.put('bolt.didsa', {
      ..._singlePartPayload(id: 'part-bolt', name: 'Bolt'),
      'section_planes': [
        {'k': 2},
      ],
    });
    storage.put('top.didsa', {
      ..._singlePartPayload(id: 'part-top', name: 'Top', occurrences: [_occurrence('occ-1', 'bolt.didsa')]),
      'section_planes': [
        {'k': 1},
      ],
    });

    final result = await composer.compose(root, 'top.didsa');

    expect(result.rootClientExtras['section_planes'], [
      {'k': 1},
    ]);
    expect(result.rootClientExtras, isNot(contains('hidden_feature_ids')), reason: 'Hide / Show is Part state now');
  });

  group('Hide / Show saved before it was Part state (the legacy top-level key)', () {
    Map<String, dynamic> rootPart(Map<String, dynamic> result) =>
        ((result['document'] as Map)['parts'] as List).cast<Map<String, dynamic>>().firstWhere((p) => p['id'] == 'part-top');

    test('moves into the root Part, so the import that follows carries it', () async {
      storage.put('top.didsa', {
        ..._singlePartPayload(id: 'part-top', name: 'Top'),
        'hidden_feature_ids': ['f1'],
      });
      final result = await composer.compose(root, 'top.didsa');
      expect(rootPart(result.documentPayload)['hidden_feature_ids'], ['f1']);
    });

    test('is left alone when the root Part already holds its own hidden set', () async {
      final payload = _singlePartPayload(id: 'part-top', name: 'Top');
      ((payload['document'] as Map)['parts'] as List).cast<Map<String, dynamic>>().single['hidden_feature_ids'] = ['own'];
      storage.put('top.didsa', {...payload, 'hidden_feature_ids': ['legacy']});
      final result = await composer.compose(root, 'top.didsa');
      expect(rootPart(result.documentPayload)['hidden_feature_ids'], ['own']);
    });

    test('is not read from a child file\'s top level', () async {
      storage.put('bolt.didsa', {
        ..._singlePartPayload(id: 'part-bolt', name: 'Bolt'),
        'hidden_feature_ids': ['child-hidden'],
      });
      storage.put(
        'top.didsa',
        _singlePartPayload(id: 'part-top', name: 'Top', occurrences: [_occurrence('occ-1', 'bolt.didsa')]),
      );
      final result = await composer.compose(root, 'top.didsa');
      final parts = ((result.documentPayload['document'] as Map)['parts'] as List).cast<Map<String, dynamic>>();
      expect(parts.where((p) => p.containsKey('hidden_feature_ids')), isEmpty);
    });
  });

  // Bug report 2026-10-14, item 3: two files sharing a Part id (a Save As copy
  // that was then edited) used to collapse into one Part, with the sketches
  // and the save-back path map taken from whichever was read last.
  group('id collisions between different files', () {
    Map<String, dynamic> sharedIdFile(String name, {double depth = 10}) => {
      'schema_version': 2,
      'document': {
        'id': 'doc-shared',
        'root_part_id': 'part-shared',
        'parts': [
          {
            'id': 'part-shared',
            'name': name,
            'features': [
              {'id': 'f-sketch', 'type': 'sketch', 'sketch_id': 'sk-shared'},
              {'id': 'f-extrude', 'type': 'extrude', 'end_distance': depth},
            ],
            'occurrences': <Map<String, dynamic>>[],
            'mates': [],
          },
        ],
      },
      'sketches': [
        {'id': 'sk-shared', 'entities': [], 'constraints': [], 'plane': null, 'depth_marker': depth},
      ],
    };

    test('two files with the same Part id at different paths compose to two Parts', () async {
      storage.put('a.didsa', sharedIdFile('A', depth: 800));
      storage.put('b.didsa', sharedIdFile('B', depth: 1600));
      storage.put(
        'top.didsa',
        _singlePartPayload(
          id: 'part-top',
          name: 'Top',
          occurrences: [_occurrence('occ-a', 'a.didsa'), _occurrence('occ-b', 'b.didsa')],
        ),
      );

      final result = await composer.compose(root, 'top.didsa');

      final parts = (result.documentPayload['document']['parts'] as List).cast<Map<String, dynamic>>();
      expect(parts, hasLength(3));
      expect(result.relativePathByPartId, hasLength(3));
      final idForA = result.relativePathByPartId.entries.firstWhere((e) => e.value == 'a.didsa').key;
      final idForB = result.relativePathByPartId.entries.firstWhere((e) => e.value == 'b.didsa').key;
      expect(idForA, isNot(idForB));
      final top = parts.firstWhere((p) => p['id'] == 'part-top');
      final resolved = [for (final o in top['occurrences'] as List) (o as Map)['resolved_part_id']];
      expect(resolved, [idForA, idForB]);
      // Each Part keeps its own content, and its sketch feature points at a
      // sketch that exists in the payload with that Part's own content.
      final sketches = (result.documentPayload['sketches'] as List).cast<Map<String, dynamic>>();
      expect(sketches, hasLength(2));
      for (final entry in {idForA: 800, idForB: 1600}.entries) {
        final part = parts.firstWhere((p) => p['id'] == entry.key);
        final extrude = (part['features'] as List).cast<Map<String, dynamic>>().last;
        expect(extrude['end_distance'], entry.value);
        final sketchFeature = (part['features'] as List).cast<Map<String, dynamic>>().first;
        final sketch = sketches.firstWhere((s) => s['id'] == sketchFeature['sketch_id']);
        expect(sketch['depth_marker'], entry.value);
      }
    });

    test('the same file reached twice is still a plain dedup, not a re-mint', () async {
      storage.put('a.didsa', sharedIdFile('A'));
      storage.put(
        'top.didsa',
        _singlePartPayload(
          id: 'part-top',
          name: 'Top',
          occurrences: [_occurrence('occ-1', 'a.didsa'), _occurrence('occ-2', 'a.didsa')],
        ),
      );

      final result = await composer.compose(root, 'top.didsa');

      expect(result.relativePathByPartId['part-shared'], 'a.didsa');
      expect((result.documentPayload['document']['parts'] as List), hasLength(2));
    });
  });
  test('a legacy .DIDSAprt external_ref finds the migrated .didsa file and is rewritten to it', () async {
    storage.put('Frame_A.didsa', _singlePartPayload(id: 'part-a', name: 'A'));
    storage.put(
      'Frame.didsa',
      _singlePartPayload(id: 'part-frame', name: 'Frame', occurrences: [_occurrence('occ-1', 'Frame_A.DIDSAprt')]),
    );

    final result = await composer.compose(root, 'Frame.didsa');

    final frame = (result.documentPayload['document']['parts'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((part) => part['id'] == 'part-frame');
    final occurrence = (frame['occurrences'] as List).single as Map<String, dynamic>;
    expect(occurrence['resolved_part_id'], 'part-a');
    expect(occurrence['external_ref'], 'Frame_A.didsa');
    expect(result.relativePathByPartId['part-a'], 'Frame_A.didsa');
  });

  test('the exact name wins over an alternative extension', () async {
    storage.put('Frame_A.DIDSAprt', _singlePartPayload(id: 'part-legacy', name: 'Legacy'));
    storage.put('Frame_A.didsa', _singlePartPayload(id: 'part-new', name: 'New'));
    storage.put(
      'Frame.didsa',
      _singlePartPayload(id: 'part-frame', name: 'Frame', occurrences: [_occurrence('occ-1', 'Frame_A.DIDSAprt')]),
    );

    final result = await composer.compose(root, 'Frame.didsa');

    expect(result.relativePathByPartId.values, contains('Frame_A.DIDSAprt'));
    expect(result.relativePathByPartId.values, isNot(contains('Frame_A.didsa')));
  });

  test('the same file referenced under two extensions is one Part, not two', () async {
    storage.put('Frame_A.didsa', _singlePartPayload(id: 'part-a', name: 'A'));
    storage.put(
      'Frame.didsa',
      _singlePartPayload(
        id: 'part-frame',
        name: 'Frame',
        occurrences: [_occurrence('occ-1', 'Frame_A.DIDSAprt'), _occurrence('occ-2', 'Frame_A.didsa')],
      ),
    );

    final result = await composer.compose(root, 'Frame.didsa');

    expect(result.documentPayload['document']['parts'] as List, hasLength(2));
  });

  // Origin scope O1 (native version 2): a referenced file of another version than the root is refused, naming it, not read with the
  // root's rules; the composed payload carries the root's version.
  test('a referenced file of another schema_version than the root is a FormatException naming it', () async {
    storage.put('bolt.didsa', {..._singlePartPayload(id: 'part-bolt', name: 'Bolt'), 'schema_version': 1});
    storage.put('top.didsa', _singlePartPayload(id: 'part-top', name: 'Top', occurrences: [_occurrence('occ-1', 'bolt.didsa')]));
    await expectLater(
      composer.compose(root, 'top.didsa'),
      throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('bolt.didsa is a version 1 save'))),
    );
  });

  test('the composed payload carries the root file\'s schema_version', () async {
    storage.put('bolt.didsa', _singlePartPayload(id: 'part-bolt', name: 'Bolt'));
    storage.put('top.didsa', _singlePartPayload(id: 'part-top', name: 'Top', occurrences: [_occurrence('occ-1', 'bolt.didsa')]));
    final result = await composer.compose(root, 'top.didsa');
    expect(result.documentPayload['schema_version'], 2);
  });

  // B3 (P3's review): a project file that is valid JSON of the wrong shape was a TypeError nobody caught, so the Open banner never came; it
  // is a FormatException like a file that is not JSON at all.
  group('a project file of the wrong shape', () {
    for (final entry in {
      'a list': '[1, 2, 3]',
      'a document that is not an object': '{"document": 5}',
      'a document without parts': '{"document": {"id": "d"}}',
      'parts that are not objects': '{"document": {"parts": [1]}}',
      // B4 (B3's review): a sketch's id is read as a String later; one that is not was a TypeError, not the banner's message.
      'a sketch whose id is not a String': '{"document": {"parts": [{"id": "p"}]}, "sketches": [{"id": 7}]}',
      'a part whose id is not a String': '{"document": {"parts": [{"id": 7}]}}',
    }.entries) {
      test('the root file is ${entry.key}: a FormatException that names the file', () async {
        storage.putText('top.didsa', entry.value);
        await expectLater(
          composer.compose(root, 'top.didsa'),
          throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('top.didsa is not a valid .didsa save'))),
        );
      });

      test('a referenced file is ${entry.key}: the same FormatException, naming that file', () async {
        storage.putText('bolt.didsa', entry.value);
        storage.put(
          'top.didsa',
          _singlePartPayload(id: 'part-top', name: 'Top', occurrences: [_occurrence('occ-1', 'bolt.didsa')]),
        );
        await expectLater(
          composer.compose(root, 'top.didsa'),
          throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('bolt.didsa'))),
        );
      });
    }
  });
}
