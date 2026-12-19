import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/assembly/assembly_document_client.dart';
import 'package:didsa_cad_client/assembly/assembly_graph_composer.dart';
import 'package:didsa_cad_client/assembly/save_all.dart';
import 'package:didsa_cad_client/storage/file_cache.dart';
import 'package:didsa_cad_client/storage/file_handle.dart';
import 'package:didsa_cad_client/storage/project_root.dart';
import 'package:didsa_cad_client/storage/server/sync_conflicts.dart';
import 'package:didsa_cad_client/storage/server/sync_state.dart';
import 'package:didsa_cad_client/storage/storage_service.dart';

/// Same in-memory fake used by `assembly_graph_composer_test.dart` - kept
/// as a private copy here (this codebase's own convention for small test
/// fakes, e.g. every `test_feature_*.py`'s own helper functions are
/// copy-pasted rather than shared via a common module).
class _FakeStorageService with FileByFileCommit implements StorageService {
  final Map<String, Uint8List> files = {};

  /// Relative paths whose [writeFile] should throw [StorageException] -
  /// `saveAll`'s own partial-failure test uses this to simulate a revoked
  /// SAF grant/disk-full write without touching every other path's write.
  final Set<String> failOnWrite = {};

  /// Modified times a test sets to simulate a file changed outside the app (default 2026-01-01 for every file).
  final Map<String, DateTime> mtimes = {};

  void put(String relativePath, Map<String, dynamic> payload) {
    files[relativePath] = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
  }

  @override
  Future<ProjectRoot> pickOrCreateProjectRoot({String suggestedName = 'didsa/projects'}) =>
      throw UnimplementedError();

  @override
  Future<ProjectRoot?> lastUsedProjectRoot() => throw UnimplementedError();

  @override
  Future<FileHandle?> resolve(ProjectRoot root, String relativePath) async {
    if (!files.containsKey(relativePath)) return null;
    return DesktopFileHandle(root: root as DesktopProjectRoot, relativePath: relativePath, path: relativePath);
  }

  @override
  Future<Uint8List> readFile(FileHandle handle) async {
    if (!files.containsKey(handle.relativePath)) {
      throw StorageException('Failed to read ${handle.relativePath}');
    }
    return files[handle.relativePath]!;
  }

  @override
  Future<FileHandle> writeFile(ProjectRoot root, String relativePath, Uint8List bytes, {int? baseVersion}) async {
    if (failOnWrite.contains(relativePath)) {
      throw StorageException('Failed to write $relativePath');
    }
    files[relativePath] = bytes;
    return DesktopFileHandle(root: root as DesktopProjectRoot, relativePath: relativePath, path: relativePath);
  }

  @override
  Future<DateTime?> lastModified(FileHandle handle) async => mtimes[handle.relativePath] ?? DateTime(2026, 1, 1);

  @override
  Future<bool> exists(FileHandle handle) async => files.containsKey(handle.relativePath);

  @override
  Future<List<String>> listFiles(ProjectRoot root, {String? extensionFilter}) async => files.keys.toList();

  @override
  Future<FileHandle> renameFile(ProjectRoot root, String relativePath, String newFileName) =>
      throw UnimplementedError();
}

/// A server-project-like storage: `supportsCommit` is true, and `commit` is recorded (and can be made to fail) instead of writing.
class _CommitStorage extends _FakeStorageService {
  final List<List<FileChange>> commits = [];
  Object? commitThrows;
  List<String> queuedPaths = const [];

  @override
  bool supportsCommit(ProjectRoot root) => true;

  @override
  Future<CommitOutcome> commit(ProjectRoot root, List<FileChange> changes, {String? message}) async {
    commits.add(changes);
    final error = commitThrows;
    if (error != null) throw error;
    return CommitOutcome(
      sent: [for (final c in changes) if (!queuedPaths.contains(c.path)) c.path],
      queued: queuedPaths,
    );
  }
}

Map<String, dynamic> _singlePartPayload({
  required String id,
  required String name,
  List<Map<String, dynamic>> occurrences = const [],
}) => {
  'schema_version': 2,
  'document': {
    'id': 'doc-$id',
    'root_part_id': id,
    'parts': [
      {'id': id, 'name': name, 'features': [], 'occurrences': occurrences, 'mates': []},
    ],
  },
  'sketches': [],
};

/// Phase 16 (`docs/assembly-scope.md` §2s): the same `_occurrence` shape
/// `assembly_graph_composer_test.dart`'s own fixture already establishes -
/// duplicated here per this file's existing small-fake convention rather
/// than shared.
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

http.Response _jsonResponse(Object body, {int status = 200}) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

void main() {
  late DesktopProjectRoot root;

  setUp(() {
    root = const DesktopProjectRoot('/fake/project');
  });

  test('openAssembly composes the graph and imports it via one importNative call', () async {
    final storage = _FakeStorageService();
    storage.put('top.didsa', _singlePartPayload(id: 'part-top', name: 'Top'));
    final tempDir = await Directory.systemTemp.createTemp('didsa_assembly_doc_client_test_');
    addTearDown(() => tempDir.delete(recursive: true));

    Map<String, dynamic>? capturedImportBody;
    final documentApiClient = DocumentApiClient(
      httpClient: MockClient((request) async {
        if (request.method == 'POST' && request.url.path.endsWith('/import/native')) {
          capturedImportBody = jsonDecode(request.body) as Map<String, dynamic>;
          return _jsonResponse({'document_id': 'doc-1', 'part_ids': ['part-top']});
        }
        return _jsonResponse({}, status: 404);
      }),
    );
    final client = AssemblyDocumentClient(
      storageService: storage,
      documentApiClient: documentApiClient,
      composer: AssemblyGraphComposer(
        storageService: storage,
        fileCache: FileCache(cacheDirectory: tempDir),
      ),
    );

    final opened = await client.openAssembly(root, 'top.didsa');

    expect(opened.rootPartId, 'part-top');
    expect(opened.relativePathByPartId, {'part-top': 'top.didsa'});
    expect(capturedImportBody, isNotNull);
    expect(capturedImportBody!['document']['root_part_id'], 'part-top');
  });

  test('fetchAssemblyMesh parses the backend response into an AssemblyMeshDto', () async {
    final storage = _FakeStorageService();
    final documentApiClient = DocumentApiClient(
      httpClient: MockClient((request) async {
        expect(request.url.path, endsWith('/parts/part-top/assembly-mesh'));
        return _jsonResponse({
          'geometry': [
            {
              'part_id': 'part-top',
              'bodies': [
                {
                  'body_id': 'body-1',
                  'source': 'computed',
                  'mesh': {
                    'vertices': [[0.0, 0.0, 0.0]],
                    'normals': [[0.0, 0.0, 1.0]],
                    'triangle_indices': [],
                    'face_ids': [],
                  },
                },
              ],
            },
          ],
          'instances': [
            {
              'occurrence_path': [],
              'part_id': 'part-top',
              'world_transform': {
                'translation': [0.0, 0.0, 0.0],
                'rotation_axis': [0.0, 0.0, 1.0],
                'rotation_angle_degrees': 0.0,
              },
              'hidden': false,
            },
          ],
        });
      }),
    );
    final client = AssemblyDocumentClient(storageService: storage, documentApiClient: documentApiClient);

    final mesh = await client.fetchAssemblyMesh('part-top');

    expect(mesh.geometry, hasLength(1));
    expect(mesh.geometry.single.partId, 'part-top');
    expect(mesh.instances, hasLength(1));
    expect(mesh.instances.single.occurrencePath, isEmpty);
  });

  test('savePart with remintIdentity writes the copy under fresh document/Part/sketch ids', () async {
    final storage = _FakeStorageService();
    final source = {
      ..._singlePartPayload(id: 'part-top', name: 'Top'),
      'sketches': [
        {'id': 'sk-1', 'entities': []},
      ],
    };
    final documentApiClient = DocumentApiClient(httpClient: MockClient((request) async => _jsonResponse(source)));
    final client = AssemblyDocumentClient(storageService: storage, documentApiClient: documentApiClient);

    await client.savePart(root, 'part-top', 'copy.didsa', remintIdentity: true);
    await client.savePart(root, 'part-top', 'plain.didsa');

    final copy = jsonDecode(utf8.decode(storage.files['copy.didsa']!)) as Map<String, dynamic>;
    final plain = jsonDecode(utf8.decode(storage.files['plain.didsa']!)) as Map<String, dynamic>;
    final copyPart = ((copy['document'] as Map)['parts'] as List).single as Map;
    expect(copyPart['id'], isNot('part-top'));
    expect((copy['document'] as Map)['root_part_id'], copyPart['id']);
    expect((copy['document'] as Map)['id'], isNot('doc-part-top'));
    expect(((copy['sketches'] as List).single as Map)['id'], isNot('sk-1'));
    // A plain Save never re-mints.
    expect((((plain['document'] as Map)['parts'] as List).single as Map)['id'], 'part-top');
  });

  test('savePart with extras merges them at the top level; saveAll passes them for the root only', () async {
    final storage = _FakeStorageService();
    final documentApiClient = DocumentApiClient(
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/import/native')) {
          return _jsonResponse({'document_id': 'd', 'part_ids': ['part-top']});
        }
        return _jsonResponse(_singlePartPayload(id: request.url.queryParameters['part_id'] ?? 'part-top', name: 'X'));
      }),
    );
    final client = AssemblyDocumentClient(storageService: storage, documentApiClient: documentApiClient);
    final extras = {
      'hidden_feature_ids': ['f1'],
      'section_planes': [
        {'k': 1},
      ],
    };

    await client.savePart(root, 'part-top', 'top.didsa', extras: extras);
    final written = jsonDecode(utf8.decode(storage.files['top.didsa']!)) as Map<String, dynamic>;
    expect(written['hidden_feature_ids'], ['f1']);
    expect(written['section_planes'], hasLength(1));
    expect(written['document'], isNotNull);

    await client.saveAll(
      root,
      _singlePartPayload(id: 'part-top', name: 'Top'),
      {'part-top': 'a.didsa', 'part-2': 'b.didsa'},
      extrasByPartId: {'part-top': extras},
    );
    final rootFile = jsonDecode(utf8.decode(storage.files['a.didsa']!)) as Map<String, dynamic>;
    final childFile = jsonDecode(utf8.decode(storage.files['b.didsa']!)) as Map<String, dynamic>;
    expect(rootFile['hidden_feature_ids'], ['f1']);
    expect(childFile.containsKey('hidden_feature_ids'), isFalse);
  });

  test('savePart exports one Part and writes it to the given relative path', () async {
    final storage = _FakeStorageService();
    String? capturedPartIdParam;
    final documentApiClient = DocumentApiClient(
      httpClient: MockClient((request) async {
        capturedPartIdParam = request.url.queryParameters['part_id'];
        return _jsonResponse(_singlePartPayload(id: 'part-top', name: 'Top'));
      }),
    );
    final client = AssemblyDocumentClient(storageService: storage, documentApiClient: documentApiClient);

    await client.savePart(root, 'part-top', 'top.didsa');

    expect(capturedPartIdParam, 'part-top');
    expect(storage.files.containsKey('top.didsa'), isTrue);
    final written = jsonDecode(utf8.decode(storage.files['top.didsa']!)) as Map<String, dynamic>;
    expect(written['document']['parts'][0]['id'], 'part-top');
  });

  group('stampExternalRefs', () {
    test('rewrites external_ref by resolved_part_id, leaving an unresolved one untouched', () {
      final payload = {
        'document': {
          'parts': [
            {
              'id': 'part-top',
              'occurrences': [
                {'id': 'occ-1', 'resolved_part_id': 'part-child', 'external_ref': 'old.DIDSAprt'},
                {'id': 'occ-2', 'resolved_part_id': 'part-unresolved', 'external_ref': null},
              ],
            },
          ],
        },
      };

      final stamped = stampExternalRefs(
        documentPayload: payload,
        relativePathByPartId: {'part-child': 'new.DIDSAprt'},
      );

      final occurrences =
          ((stamped['document'] as Map)['parts'] as List)[0]['occurrences'] as List;
      expect((occurrences[0] as Map)['external_ref'], 'new.DIDSAprt');
      expect((occurrences[1] as Map)['external_ref'], isNull);
    });
  });

  // Bug report 2026-12-18 (W1): what Save and Save All may write.
  group('projectPartIds / onlyProjectParts / findSharedFile', () {
    Map<String, dynamic> session(List<Map<String, dynamic>> parts, {String root = 'top'}) => {
          'schema_version': 2,
          'hidden_feature_ids': ['f-old'],
          'document': {'id': 'doc', 'root_part_id': root, 'parts': parts},
          'sketches': [{'id': 'sk-1'}],
        };
    Map<String, dynamic> part(String id, [List<String> places = const []]) => {
          'id': id,
          'occurrences': [
            for (final child in places) {'id': 'occ-$child', 'resolved_part_id': child},
          ],
        };

    test('the root and everything it places, at any depth; not the other Parts in the session', () {
      final payload = session([
        part('top', ['sub', 'leaf-a']),
        part('sub', ['leaf-b']),
        part('leaf-a'),
        part('leaf-b'),
        part('stale-asm', ['stale-part']),
        part('stale-part'),
      ]);
      expect(projectPartIds(payload, 'top'), {'top', 'sub', 'leaf-a', 'leaf-b'});
    });

    test('a cycle, an unresolved occurrence and a root missing from the payload are safe', () {
      final payload = session([
        part('top', ['sub']),
        part('sub', ['top']),
        {
          'id': 'x',
          'occurrences': [
            {'id': 'occ-unresolved', 'external_ref': 'gone.didsa'},
          ],
        },
      ]);
      expect(projectPartIds(payload, 'top'), {'top', 'sub'});
      expect(projectPartIds(payload, 'x'), {'x'});
      expect(projectPartIds(payload, 'nowhere'), {'nowhere'});
    });

    test('onlyProjectParts keeps those Parts, makes the given one the root and drops the old root\'s hidden set', () {
      final payload = session([part('old'), part('asm', ['p1']), part('p1')], root: 'old');
      final trimmed = onlyProjectParts(payload, projectPartIds(payload, 'asm'), rootPartId: 'asm');
      expect(trimmed['document']['root_part_id'], 'asm');
      expect([for (final p in trimmed['document']['parts'] as List) p['id']], ['asm', 'p1']);
      expect(trimmed.containsKey('hidden_feature_ids'), isFalse);
      expect(trimmed['sketches'], payload['sketches']);
      expect(trimmed['schema_version'], 2);
    });

    test('findSharedFile compares names like the Open list does', () {
      expect(findSharedFile({'a': 'A.didsa', 'b': 'sub/A.didsa'}), isNull);
      final shared = findSharedFile({'a': 'A.didsa', 'b': 'B.didsa', 'c': 'a.DIDSAprt'});
      expect(shared?.firstPartId, 'a');
      expect(shared?.secondPartId, 'c');
    });
  });

  group('saveAll', () {
    Map<String, dynamic> twoPartSession() => {
      'schema_version': 2,
      'document': {
        'id': 'doc-1',
        'root_part_id': 'part-top',
        'parts': [
          {
            'id': 'part-top',
            'name': 'Top',
            'features': [],
            'occurrences': [
              {
                'id': 'occ-1',
                'external_ref': 'bracket.DIDSAprt', // stale bare filename
                'resolved_part_id': 'part-child',
                'transform': null,
                'suppressed': false,
                'hidden': false,
              },
            ],
            'mates': [],
          },
          {'id': 'part-child', 'name': 'Child', 'features': [], 'occurrences': [], 'mates': []},
        ],
      },
      'sketches': [],
    };

    /// A router mock covering both requests `saveAll` makes: the one
    /// `importNative` (the stamped re-import) and one `exportNative` per
    /// Part (`savePart`'s own single-Part export, echoing back whichever
    /// Part the just-captured import body now holds - i.e. the *stamped*
    /// `external_ref`, not the stale one `twoPartSession` started with).
    ({DocumentApiClient client, Map<String, dynamic>? Function() capturedImportBody}) routedClient() {
      Map<String, dynamic>? capturedImportBody;
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          if (request.method == 'POST' && request.url.path.endsWith('/import/native')) {
            capturedImportBody = jsonDecode(request.body) as Map<String, dynamic>;
            return _jsonResponse({'document_id': 'doc-1', 'part_ids': ['part-top', 'part-child']});
          }
          if (request.method == 'GET' && request.url.path.endsWith('/export/native')) {
            final partId = request.url.queryParameters['part_id'];
            final part = (capturedImportBody!['document']['parts'] as List)
                .cast<Map<String, dynamic>>()
                .firstWhere((p) => p['id'] == partId);
            return _jsonResponse({
              'schema_version': 2,
              'document': {'id': 'doc-1', 'root_part_id': partId, 'parts': [part]},
              'sketches': [],
            });
          }
          return _jsonResponse({}, status: 404);
        }),
      );
      return (client: client, capturedImportBody: () => capturedImportBody);
    }

    test('stamps every external_ref, re-imports, then writes every Part\'s own file', () async {
      final storage = _FakeStorageService();
      final routed = routedClient();
      final client = AssemblyDocumentClient(storageService: storage, documentApiClient: routed.client);

      final result = await client.saveAll(
        root,
        twoPartSession(),
        {'part-top': 'top.DIDSAprt', 'part-child': 'bracket_child.DIDSAprt'},
      );

      expect(result.hasFailures, isFalse);
      expect(result.savedRelativePaths, unorderedEquals(['top.DIDSAprt', 'bracket_child.DIDSAprt']));

      final importedTop = (routed.capturedImportBody()!['document']['parts'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((p) => p['id'] == 'part-top');
      final importedOccurrence = (importedTop['occurrences'] as List).single as Map<String, dynamic>;
      expect(importedOccurrence['external_ref'], 'bracket_child.DIDSAprt');

      final writtenTop = jsonDecode(utf8.decode(storage.files['top.DIDSAprt']!)) as Map<String, dynamic>;
      final writtenOccurrence =
          ((writtenTop['document']['parts'] as List)[0] as Map)['occurrences'][0] as Map<String, dynamic>;
      expect(writtenOccurrence['external_ref'], 'bracket_child.DIDSAprt');
    });

    // Bug report 2026-12-18 (W1): an older Part saved under the open assembly's file name replaced it.
    test('two Parts on one file (any extension, any case) is refused before anything is imported or written', () async {
      final storage = _FakeStorageService();
      final routed = routedClient();
      final client = AssemblyDocumentClient(storageService: storage, documentApiClient: routed.client);

      await expectLater(
        client.saveAll(root, twoPartSession(), {'part-top': 'Assembly.didsa', 'part-child': 'assembly.DIDSAprt'}),
        throwsA(isA<StorageException>().having((e) => e.message, 'message', allOf(contains('"Top"'), contains('"Child"')))),
      );
      expect(routed.capturedImportBody(), isNull);
      expect(storage.files, isEmpty);
    });

    // W2 (bug report 2026-12-18): Save All writes only the rows that changed; the files of the others still go into the references.
    test('knownPathsByPartId: a Part not written this time still gets its file stamped into the parent, and is not written', () async {
      final storage = _FakeStorageService();
      final routed = routedClient();
      final client = AssemblyDocumentClient(storageService: storage, documentApiClient: routed.client);

      final result = await client.saveAll(
        root,
        twoPartSession(),
        {'part-top': 'top.DIDSAprt'},
        knownPathsByPartId: {'part-child': 'bracket_child.DIDSAprt'},
      );

      expect(result.savedRelativePaths, ['top.DIDSAprt']);
      expect(storage.files.keys, ['top.DIDSAprt']);
      final writtenTop = jsonDecode(utf8.decode(storage.files['top.DIDSAprt']!)) as Map<String, dynamic>;
      expect(((writtenTop['document']['parts'] as List)[0] as Map)['occurrences'][0]['external_ref'], 'bracket_child.DIDSAprt');
    });

    test('collects a per-Part StorageException without aborting the rest', () async {
      final storage = _FakeStorageService()..failOnWrite.add('bracket_child.DIDSAprt');
      final routed = routedClient();
      final client = AssemblyDocumentClient(storageService: storage, documentApiClient: routed.client);

      final result = await client.saveAll(
        root,
        twoPartSession(),
        {'part-top': 'top.DIDSAprt', 'part-child': 'bracket_child.DIDSAprt'},
      );

      expect(result.savedRelativePaths, ['top.DIDSAprt']);
      expect(result.failures, hasLength(1));
      expect(result.failures.single.partId, 'part-child');
      expect(result.failures.single.relativePath, 'bracket_child.DIDSAprt');
    });

    group('Save All through the storage layer (shared storage S2)', () {
      test('a storage with a commit gets ONE commit of every file, in placed-first order, and no file-by-file writes', () async {
        final storage = _CommitStorage();
        final routed = routedClient();
        final client = AssemblyDocumentClient(storageService: storage, documentApiClient: routed.client);

        final result = await client.saveAll(
          root,
          twoPartSession(),
          {'part-top': 'top.didsa', 'part-child': 'child.didsa'},
          commitMessage: 'Save All',
        );

        expect(storage.commits, hasLength(1));
        expect(storage.commits.single.map((c) => c.path), ['child.didsa', 'top.didsa'], reason: 'a placed file is written before the file that places it');
        expect(storage.files, isEmpty, reason: 'nothing went through writeFile');
        expect(result.savedRelativePaths, ['child.didsa', 'top.didsa']);
        final top = jsonDecode(utf8.decode(storage.commits.single.last.bytes)) as Map<String, dynamic>;
        expect(((top['document']['parts'] as List).single as Map)['occurrences'][0]['external_ref'], 'child.didsa');
      });

      test('a clash (SyncConflictException) propagates for the caller to settle', () async {
        final storage = _CommitStorage()
          ..commitThrows = SyncConflictException([
            SyncConflict(path: 'top.didsa', clash: const SyncClash(reason: 'changed', currentVersion: 2, modifiedBy: 'Quest 3'), queuedAt: DateTime(2026, 11, 13)),
          ]);
        final client = AssemblyDocumentClient(storageService: storage, documentApiClient: routedClient().client);

        await expectLater(
          client.saveAll(root, twoPartSession(), {'part-top': 'top.didsa', 'part-child': 'child.didsa'}),
          throwsA(isA<SyncConflictException>()),
        );
      });

      test('any other commit failure fails every file of it (all or nothing), none saved', () async {
        final storage = _CommitStorage()..commitThrows = StorageException('The project store refused the key (401).');
        final client = AssemblyDocumentClient(storageService: storage, documentApiClient: routedClient().client);

        final result = await client.saveAll(root, twoPartSession(), {'part-top': 'top.didsa', 'part-child': 'child.didsa'});

        expect(result.savedRelativePaths, isEmpty);
        expect(result.failures.map((f) => f.relativePath), unorderedEquals(['top.didsa', 'child.didsa']));
        expect(result.failures.first.message, contains('401'));
      });

      test('saved while the store is unreachable: the queued files are reported apart from the saved ones', () async {
        final storage = _CommitStorage()..queuedPaths = ['top.didsa', 'child.didsa'];
        final client = AssemblyDocumentClient(storageService: storage, documentApiClient: routedClient().client);

        final result = await client.saveAll(root, twoPartSession(), {'part-top': 'top.didsa', 'part-child': 'child.didsa'});

        expect(result.savedRelativePaths, isEmpty);
        expect(result.queuedRelativePaths, unorderedEquals(['top.didsa', 'child.didsa']));
        expect(result.hasFailures, isFalse);
      });
    });

    group('changed on disk meanwhile? (decision S0-8, local folders)', () {
      Future<(_FakeStorageService, AssemblyDocumentClient)> readThenChange() async {
        final storage = _FakeStorageService();
        final client = AssemblyDocumentClient(storageService: storage, documentApiClient: routedClient().client);
        storage.put('top.didsa', _singlePartPayload(id: 'part-top', name: 'Top'));
        storage.put('child.didsa', _singlePartPayload(id: 'part-child', name: 'Child'));
        // This session read both files at their modified time...
        client.stamps.record(root, 'top.didsa', DateTime(2026, 1, 1));
        client.stamps.record(root, 'child.didsa', DateTime(2026, 1, 1));
        // ...and then something else changed one of them.
        storage.files['top.didsa'] = Uint8List.fromList(utf8.encode('{"edited":"elsewhere"}'));
        storage.mtimes['top.didsa'] = DateTime(2026, 5, 5);
        return (storage, client);
      }

      test('changedOnDisk names the files whose modified time is later than when they were read', () async {
        final (_, client) = await readThenChange();
        expect(await client.changedOnDisk(root, ['top.didsa', 'child.didsa', 'never-read.didsa']), ['top.didsa']);
      });

      test('with no question asked (no callback), Save All writes everything as it always did', () async {
        final (storage, client) = await readThenChange();
        final result = await client.saveAll(root, twoPartSession(), {'part-top': 'top.didsa', 'part-child': 'child.didsa'});
        expect(result.savedRelativePaths, unorderedEquals(['top.didsa', 'child.didsa']));
        expect(utf8.decode(storage.files['top.didsa']!), isNot('{"edited":"elsewhere"}'));
      });

      test('Skip: the changed file is left as it is on disk, the others are written', () async {
        final (storage, client) = await readThenChange();
        List<String>? asked;
        final result = await client.saveAll(
          root,
          twoPartSession(),
          {'part-top': 'top.didsa', 'part-child': 'child.didsa'},
          onChangedOnDisk: (changed) async {
            asked = changed;
            return ChangedOnDiskChoice.skipChanged;
          },
        );
        expect(asked, ['top.didsa']);
        expect(result.skippedRelativePaths, ['top.didsa']);
        expect(result.savedRelativePaths, ['child.didsa']);
        expect(utf8.decode(storage.files['top.didsa']!), '{"edited":"elsewhere"}');
      });

      test('Overwrite writes the changed file too; Cancel writes nothing', () async {
        var (storage, client) = await readThenChange();
        var result = await client.saveAll(
          root,
          twoPartSession(),
          {'part-top': 'top.didsa', 'part-child': 'child.didsa'},
          onChangedOnDisk: (_) async => ChangedOnDiskChoice.overwrite,
        );
        expect(result.savedRelativePaths, unorderedEquals(['top.didsa', 'child.didsa']));
        expect(utf8.decode(storage.files['top.didsa']!), isNot('{"edited":"elsewhere"}'));

        (storage, client) = await readThenChange();
        result = await client.saveAll(
          root,
          twoPartSession(),
          {'part-top': 'top.didsa', 'part-child': 'child.didsa'},
          onChangedOnDisk: (_) async => ChangedOnDiskChoice.cancel,
        );
        expect(result.cancelled, isTrue);
        expect(result.savedRelativePaths, isEmpty);
        expect(utf8.decode(storage.files['top.didsa']!), '{"edited":"elsewhere"}');
      });

      test('no question is asked when nothing changed, and a file this session just wrote is not "changed" next time', () async {
        final storage = _FakeStorageService();
        final client = AssemblyDocumentClient(storageService: storage, documentApiClient: routedClient().client);
        var asked = false;
        Future<ChangedOnDiskChoice> ask(List<String> _) async {
          asked = true;
          return ChangedOnDiskChoice.cancel;
        }

        await client.saveAll(root, twoPartSession(), {'part-top': 'top.didsa', 'part-child': 'child.didsa'}, onChangedOnDisk: ask);
        storage.mtimes['top.didsa'] = DateTime(2026, 1, 1); // the stamp taken after the write is this same time
        await client.saveAll(root, twoPartSession(), {'part-top': 'top.didsa', 'part-child': 'child.didsa'}, onChangedOnDisk: ask);
        expect(asked, isFalse);
      });
    });
  });

  // §6 roadmap Phase 16 (`docs/assembly-scope.md` §2s): the spike this
  // phase's own roadmap entry called for - confirming gap `[22]`
  // ("composed multi-file part_ids are session-scoped only") isn't a real
  // defect. `AssemblyGraphComposer.compose`'s own maps
  // (`resolvedByPath`/`partIdByPath`) are local variables created fresh
  // inside `compose()` itself (`assembly_graph_composer.dart:94-97`) - no
  // instance-level cache carries anything between calls - so these tests
  // pin exactly that: calling `openAssembly` more than once on the same
  // `AssemblyDocumentClient`/`AssemblyGraphComposer` instance never leaks
  // state from an earlier call into a later one.
  group('Phase 16: multi-file part-id/path persistence spike', () {
    test('open, save, and reopen the same project in one session round-trips ids and paths', () async {
      final storage = _FakeStorageService();
      storage.put('bracket.didsa', _singlePartPayload(id: 'part-bracket', name: 'Bracket'));
      storage.put(
        'top.didsa',
        _singlePartPayload(id: 'part-top', name: 'Top', occurrences: [_occurrence('occ-1', 'bracket.didsa')]),
      );
      final tempDir = await Directory.systemTemp.createTemp('didsa_assembly_doc_client_test_');
      addTearDown(() => tempDir.delete(recursive: true));

      final documentApiClient = DocumentApiClient(
        httpClient: MockClient((request) async {
          if (request.method == 'POST' && request.url.path.endsWith('/import/native')) {
            return _jsonResponse({'document_id': 'doc-1', 'part_ids': ['part-top', 'part-bracket']});
          }
          if (request.method == 'GET' && request.url.path.endsWith('/export/native')) {
            final partId = request.url.queryParameters['part_id'];
            final payload = partId == 'part-bracket'
                ? _singlePartPayload(id: 'part-bracket', name: 'Bracket')
                : _singlePartPayload(
                    id: 'part-top',
                    name: 'Top',
                    occurrences: [_occurrence('occ-1', 'bracket.didsa')],
                  );
            return _jsonResponse(payload);
          }
          return _jsonResponse({}, status: 404);
        }),
      );
      final client = AssemblyDocumentClient(
        storageService: storage,
        documentApiClient: documentApiClient,
        composer: AssemblyGraphComposer(storageService: storage, fileCache: FileCache(cacheDirectory: tempDir)),
      );

      final firstOpen = await client.openAssembly(root, 'top.didsa');

      // Simulate "edit, then Save All" happening in between the two opens.
      await client.saveAll(
        root,
        {
          'schema_version': 2,
          'document': {
            'id': 'doc-1',
            'root_part_id': 'part-top',
            'parts': [
              {
                'id': 'part-top',
                'name': 'Top',
                'features': [],
                'occurrences': [_occurrence('occ-1', 'bracket.didsa')],
                'mates': [],
              },
              {'id': 'part-bracket', 'name': 'Bracket', 'features': [], 'occurrences': [], 'mates': []},
            ],
          },
          'sketches': [],
        },
        firstOpen.relativePathByPartId,
      );

      final secondOpen = await client.openAssembly(root, 'top.didsa');

      expect(secondOpen.rootPartId, firstOpen.rootPartId);
      expect(secondOpen.relativePathByPartId, firstOpen.relativePathByPartId);
      expect(secondOpen.staleRelativePaths, isEmpty);
    });

    test('opening project B after project A cleanly supersedes it - no leaked state', () async {
      final storage = _FakeStorageService();
      storage.put('a.didsa', _singlePartPayload(id: 'part-a', name: 'A'));
      storage.put('b.didsa', _singlePartPayload(id: 'part-b', name: 'B'));
      final tempDir = await Directory.systemTemp.createTemp('didsa_assembly_doc_client_test_');
      addTearDown(() => tempDir.delete(recursive: true));

      final importBodies = <Map<String, dynamic>>[];
      final documentApiClient = DocumentApiClient(
        httpClient: MockClient((request) async {
          if (request.method == 'POST' && request.url.path.endsWith('/import/native')) {
            importBodies.add(jsonDecode(request.body) as Map<String, dynamic>);
            return _jsonResponse({'document_id': 'doc-1', 'part_ids': ['part-a']});
          }
          return _jsonResponse({}, status: 404);
        }),
      );
      final client = AssemblyDocumentClient(
        storageService: storage,
        documentApiClient: documentApiClient,
        composer: AssemblyGraphComposer(storageService: storage, fileCache: FileCache(cacheDirectory: tempDir)),
      );

      final openedA = await client.openAssembly(root, 'a.didsa');
      final openedB = await client.openAssembly(root, 'b.didsa');

      expect(openedA.relativePathByPartId, {'part-a': 'a.didsa'});
      // The second `openAssembly` call's own result must not carry over
      // project A's Part id - `compose`'s maps start empty every call.
      expect(openedB.relativePathByPartId, {'part-b': 'b.didsa'});

      expect(importBodies, hasLength(2));
      final secondImportPartIds = (importBodies[1]['document']['parts'] as List)
          .cast<Map<String, dynamic>>()
          .map((p) => p['id']);
      // `import_native` is a full replace (`AssemblyDocumentClient
      // .openAssembly`'s own doc comment) - the second call's own payload
      // carries only project B's Part, confirming no accidental merge.
      expect(secondImportPartIds, ['part-b']);
    });
  });

  test('stripSessionResolvedIds drops resolved_part_id only where an external_ref can recompute it', () {
    final exported = {
      'schema_version': 2,
      'document': {
        'id': 'd',
        'root_part_id': 'p',
        'parts': [
          {
            'id': 'p',
            'occurrences': [
              {'id': 'o1', 'external_ref': 'Frame_A.didsa', 'resolved_part_id': 'session-only'},
              {'id': 'o2', 'external_ref': null, 'resolved_part_id': 'kept'},
            ],
          },
        ],
      },
      'sketches': [],
    };

    final stripped = stripSessionResolvedIds(exported);

    final occurrences = (((stripped['document'] as Map)['parts'] as List).single as Map)['occurrences'] as List;
    expect((occurrences[0] as Map).containsKey('resolved_part_id'), isFalse);
    expect((occurrences[0] as Map)['external_ref'], 'Frame_A.didsa');
    expect((occurrences[1] as Map)['resolved_part_id'], 'kept');
  });

  // Review of W2–W6 together: a parent whose reference no longer names its child's file must be written too.
  test('partsWithStaleRefs lists the Parts that reference a Part under another file name', () {
    Map<String, dynamic> occ(String partId, String? ref) => {'id': 'o-$partId', 'resolved_part_id': partId, 'external_ref': ref};
    final payload = {
      'document': {
        'root_part_id': 'root',
        'parts': [
          {'id': 'root', 'occurrences': [occ('x', 'A.didsa'), occ('y', 'A.didsa')]},
          {'id': 'sub', 'occurrences': [occ('z', 'Z.DIDSA')]},
          {'id': 'new', 'occurrences': [occ('w', null)]},
          {'id': 'x', 'occurrences': <dynamic>[]},
        ],
      },
    };
    expect(partsWithStaleRefs(payload, {'x': 'A_2.didsa', 'y': 'A.didsa', 'z': 'Z.didsa'}), {'root'});
    expect(partsWithStaleRefs(payload, {'x': 'A.didsa', 'y': 'A.didsa', 'z': 'z.didsa'}), isEmpty);
    expect(partsWithStaleRefs(payload, {'w': 'W.didsa'}), {'new'});
  });
}

