import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/assembly/rename_file.dart';
import 'package:didsa_cad_client/storage/file_handle.dart';
import 'package:didsa_cad_client/storage/project_root.dart';
import 'package:didsa_cad_client/storage/storage_service.dart';
import 'package:didsa_cad_client/assembly/relative_path.dart';

/// A folder in memory: files by relative path, a rename that can be made to fail on a name (small test fakes are copied, not shared).
class _Folder with FileByFileCommit implements StorageService {
  final Map<String, Uint8List> files = {};
  final DesktopProjectRoot root = const DesktopProjectRoot('/fake/project');
  final Set<String> failRenameTo = {};
  final List<String> renames = [];

  /// Review: a name that differs from an existing file's only in case is taken (Windows, macOS, SAF).
  bool caseInsensitive = false;

  FileHandle _handle(String path) => DesktopFileHandle(root: root, relativePath: path, path: path);

  @override
  Future<FileHandle?> resolve(ProjectRoot root, String relativePath) async => files.containsKey(relativePath) ? _handle(relativePath) : null;

  @override
  Future<Uint8List> readFile(FileHandle handle) async => files[handle.relativePath]!;

  @override
  Future<FileHandle> writeFile(ProjectRoot root, String relativePath, Uint8List bytes, {int? baseVersion}) async {
    files[relativePath] = bytes;
    return _handle(relativePath);
  }

  @override
  Future<List<String>> listFiles(ProjectRoot root, {String? extensionFilter}) async => files.keys.toList();

  @override
  Future<FileHandle> renameFile(ProjectRoot root, String relativePath, String newFileName) async {
    final target = siblingRelativePath(relativePath, newFileName);
    if (failRenameTo.contains(target)) throw StorageException('Permission denied');
    if (!files.containsKey(relativePath)) throw StorageException('Cannot rename $relativePath: no such file');
    if (files.containsKey(target) || (caseInsensitive && files.keys.any((k) => k != relativePath && k.toLowerCase() == target.toLowerCase()))) {
      throw StorageException('A file already exists at $target');
    }
    files[target] = files.remove(relativePath)!;
    renames.add('$relativePath -> $target');
    return _handle(target);
  }

  @override
  Future<ProjectRoot> pickOrCreateProjectRoot({String suggestedName = 'didsa/projects'}) => throw UnimplementedError();
  @override
  Future<ProjectRoot?> lastUsedProjectRoot() => throw UnimplementedError();
  @override
  Future<DateTime?> lastModified(FileHandle handle) async => null;
  @override
  Future<bool> exists(FileHandle handle) async => files.containsKey(handle.relativePath);
}

Uint8List _doc(String id, [List<Map<String, Object?>> occurrences = const []]) => Uint8List.fromList(utf8.encode(jsonEncode({
      'document': {
        'root_part_id': id,
        'parts': [
          {'id': id, 'name': id, 'occurrences': occurrences},
        ],
      },
    })));

Map<String, Object?> _places(String partId, String path) => {'id': 'o-$partId', 'resolved_part_id': partId, 'ref_part_id': partId, 'external_ref': path};

List<Object?> _refs(_Folder f, String path) {
  final doc = jsonDecode(utf8.decode(f.files[path]!)) as Map;
  return [
    for (final part in (doc['document'] as Map)['parts'] as List)
      for (final o in (part as Map)['occurrences'] as List) (o as Map)['external_ref'],
  ];
}

void main() {
  group('fileNameFor', () {
    test('keeps the file\'s own extension, a typed one wins', () {
      expect(fileNameFor('Left Bracket', 'a/Bracket.didsa'), 'Left Bracket.didsa');
      expect(fileNameFor(' Left ', 'Bracket.DIDSAprt'), 'Left.DIDSAprt');
      expect(fileNameFor('Left.didsa', 'Bracket.DIDSAprt'), 'Left.didsa');
    });
  });

  group('fileNameProblem', () {
    String? problem(String typed,
            {String partId = 'a',
            String current = 'a.didsa',
            List<String> onDisk = const ['a.didsa', 'b.didsa'],
            List<PendingFileRename> pending = const [],
            Map<String, String> session = const {'a': 'a.didsa', 'b': 'b.didsa'}}) =>
        fileNameProblem(typed, partId: partId, currentPath: current, filesOnDisk: onDisk, pending: pending, sessionPaths: session);

    test('a free name is fine, a blank one says nothing, its own name is refused', () {
      expect(problem('c'), isNull);
      expect(problem('  '), '');
      expect(problem('a'), 'That is already its name');
    });
    test('review: a waiting case-only rename is not offered again', () {
      expect(
          problem('bracket',
              current: 'bracket.didsa',
              onDisk: ['Bracket.didsa'],
              session: {'a': 'bracket.didsa'},
              pending: const [PendingFileRename(partId: 'a', fromPath: 'Bracket.didsa', toPath: 'bracket.didsa')]),
          'That is already its name');
      expect(
          problem('Bracket',
              current: 'bracket.didsa',
              onDisk: ['Bracket.didsa'],
              session: {'a': 'bracket.didsa'},
              pending: const [PendingFileRename(partId: 'a', fromPath: 'Bracket.didsa', toPath: 'bracket.didsa')]),
          isNull,
          reason: 'back to the name on disk');
    });
    test('E3 (D7-3): a change of letter case alone is a rename; the same name in the other extension is still its own', () {
      expect(problem('A'), isNull);
      expect(problem('A.didsa'), isNull);
      expect(problem('a.DIDSA'), 'That is already its name');
      expect(isCaseOnlyRename(const PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'A.didsa')), isTrue);
      expect(isCaseOnlyRename(const PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'c.didsa')), isFalse);
    });
    test('a name another file has is refused, in either extension and in any case', () {
      expect(problem('b'), contains('b.didsa'));
      expect(problem('B.DIDSAprt'), isNotNull);
    });
    test('the same name in another folder is free', () {
      expect(problem('b', current: 'sub/a.didsa', onDisk: ['sub/a.didsa', 'b.didsa'], session: {'a': 'sub/a.didsa'}), isNull);
    });
    test('names a platform cannot hold are refused', () {
      for (final bad in ['x/y', r'x\y', 'x:y', 'a?', '.hidden']) {
        expect(problem(bad), isNotNull, reason: bad);
      }
      expect(problem('.didsa'), isNotNull);
    });
    test('a name another waiting rename will use is refused', () {
      final pending = [const PendingFileRename(partId: 'b', fromPath: 'b.didsa', toPath: 'c.didsa')];
      expect(problem('c', pending: pending, session: {'a': 'a.didsa', 'b': 'c.didsa'}), contains('waiting'));
    });
    test('a name a waiting rename frees can be used (the way two files swap)', () {
      final pending = [const PendingFileRename(partId: 'b', fromPath: 'b.didsa', toPath: 'c.didsa')];
      expect(problem('b', pending: pending, session: {'a': 'a.didsa', 'b': 'c.didsa'}), isNull);
    });
    test('a Part\'s own waiting rename can be renamed again, and back to its name on disk', () {
      final pending = [const PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'x.didsa')];
      const session = {'a': 'x.didsa', 'b': 'b.didsa'};
      expect(problem('y', current: 'x.didsa', pending: pending, session: session), isNull);
      expect(problem('a', current: 'x.didsa', pending: pending, session: session), isNull);
      expect(problem('x', current: 'x.didsa', pending: pending, session: session), 'That is already its name');
    });
    test('back to the name on disk is refused when another waiting rename has taken that name meanwhile', () {
      // a -> tmp freed a.didsa, b -> a took it: a cannot go back to a.didsa.
      final pending = [
        const PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'tmp.didsa'),
        const PendingFileRename(partId: 'b', fromPath: 'b.didsa', toPath: 'a.didsa'),
      ];
      const session = {'a': 'tmp.didsa', 'b': 'a.didsa'};
      expect(problem('a', current: 'tmp.didsa', pending: pending, session: session), contains('waiting'));
      // A component with no file yet that was given that path counts too.
      expect(problem('a', current: 'tmp.didsa', pending: [pending.first], session: const {'a': 'tmp.didsa', 'n': 'a.didsa'}), contains('waiting'));
      // ... and once b has moved on, it can.
      final moved = [pending.first, const PendingFileRename(partId: 'b', fromPath: 'b.didsa', toPath: 'c.didsa')];
      expect(problem('a', current: 'tmp.didsa', pending: moved, session: const {'a': 'tmp.didsa', 'b': 'c.didsa'}), isNull);
    });
    test('a path another Part of the session will write (no file yet) is taken', () {
      expect(problem('n', session: {'a': 'a.didsa', 'n': 'n.didsa'}, onDisk: ['a.didsa']), isNotNull);
    });
  });

  group('repointReferences', () {
    test('by id, and by the old path, in one pass', () {
      final doc = jsonDecode(utf8.decode(_doc('top', [
        {'id': '1', 'ref_part_id': 'a', 'external_ref': 'stale.didsa'},
        {'id': '2', 'external_ref': 'b.didsa'},
        {'id': '3', 'ref_part_id': 'z', 'external_ref': 'z.didsa'},
      ]))) as Map<String, dynamic>;
      final next = repointReferences(doc, const [
        PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'b.didsa'),
        PendingFileRename(partId: 'b', fromPath: 'b.didsa', toPath: 'a.didsa'),
      ])!;
      final refs = [for (final o in (((next['document'] as Map)['parts'] as List).single as Map)['occurrences'] as List) (o as Map)['external_ref']];
      expect(refs, ['b.didsa', 'a.didsa', 'z.didsa'], reason: 'a swap: each reference read from the file as it was');
    });
    test('null when nothing places a renamed Part', () {
      final doc = jsonDecode(utf8.decode(_doc('top', [_places('z', 'z.didsa')]))) as Map<String, dynamic>;
      expect(repointReferences(doc, const [PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'b.didsa')]), isNull);
      expect(repointReferences({'nope': 1}, const [PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'b.didsa')]), isNull);
    });
  });

  group('applyFileRenames', () {
    test('one file: moved, and the files that place it rewritten (not the session\'s own)', () async {
      final f = _Folder();
      f.files['a.didsa'] = _doc('a');
      f.files['top.didsa'] = _doc('top', [_places('a', 'a.didsa')]);
      f.files['other.didsa'] = _doc('other', [_places('a', 'a.didsa')]);
      f.files['unrelated.didsa'] = _doc('unrelated', [_places('z', 'z.didsa')]);
      f.files['broken.didsa'] = Uint8List.fromList([1, 2, 3]);
      const rename = PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'new.didsa');
      expect(await filesPlacing(f, f.root, [rename], sessionPaths: {'top.didsa', 'new.didsa'}), ['other.didsa']);
      final outcome = await applyFileRenames(f, f.root, [rename], sessionPaths: {'top.didsa', 'new.didsa'});
      expect(outcome.ok, isTrue);
      expect(outcome.rewritten, ['other.didsa']);
      expect(f.files.keys, containsAll(['new.didsa', 'top.didsa', 'other.didsa']));
      expect(f.files.keys, isNot(contains('a.didsa')));
      expect(_refs(f, 'other.didsa'), ['new.didsa']);
      expect(_refs(f, 'top.didsa'), ['a.didsa'], reason: 'the session\'s own Parts are written by Save');
      expect(f.renames, ['a.didsa -> new.didsa'], reason: 'one file: no temporary name');
    });

    test('two files swap names, through temporary names', () async {
      final f = _Folder();
      f.files['a.didsa'] = _doc('a');
      f.files['b.didsa'] = _doc('b');
      f.files['other.didsa'] = _doc('other', [_places('a', 'a.didsa'), _places('b', 'b.didsa')]);
      final outcome = await applyFileRenames(
        f,
        f.root,
        const [
          PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'b.didsa'),
          PendingFileRename(partId: 'b', fromPath: 'b.didsa', toPath: 'a.didsa'),
        ],
        sessionPaths: {'a.didsa', 'b.didsa'},
      );
      expect(outcome.ok, isTrue);
      expect(f.files.keys.toSet(), {'a.didsa', 'b.didsa', 'other.didsa'});
      expect(jsonDecode(utf8.decode(f.files['b.didsa']!))['document']['root_part_id'], 'a');
      expect(jsonDecode(utf8.decode(f.files['a.didsa']!))['document']['root_part_id'], 'b');
      expect(_refs(f, 'other.didsa'), ['b.didsa', 'a.didsa']);
    });

    test('E3 (D7-3): a case-only rename moves through a spare name, and the files placing it follow', () async {
      final f = _Folder();
      f.files['bracket.didsa'] = _doc('a');
      f.files['other.didsa'] = _doc('other', [_places('a', 'bracket.didsa')]);
      final outcome = await applyFileRenames(
        f,
        f.root,
        const [PendingFileRename(partId: 'a', fromPath: 'bracket.didsa', toPath: 'Bracket.didsa')],
        sessionPaths: {'Bracket.didsa'},
      );
      expect(outcome.ok, isTrue);
      expect(f.renames, ['bracket.didsa -> renaming-1.didsa', 'renaming-1.didsa -> Bracket.didsa']);
      expect(f.files.keys.toSet(), {'Bracket.didsa', 'other.didsa'});
      expect(_refs(f, 'other.didsa'), ['Bracket.didsa']);
    });

    test('review: a chain whose names differ only in case moves in two steps (a case-insensitive file system holds the name)', () async {
      final f = _Folder()..caseInsensitive = true;
      f.files['a.didsa'] = _doc('a');
      f.files['b.didsa'] = _doc('b');
      final outcome = await applyFileRenames(
        f,
        f.root,
        const [
          PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'B.didsa'),
          PendingFileRename(partId: 'b', fromPath: 'b.didsa', toPath: 'c.didsa'),
        ],
        sessionPaths: {'B.didsa', 'c.didsa'},
      );
      expect(outcome.ok, isTrue, reason: '${outcome.error}');
      expect(f.files.keys.toSet(), {'B.didsa', 'c.didsa'});
    });

    test('E3 (D7-2): filesPlacing reads from a listing it is given, without listing again', () async {
      final f = _Folder();
      f.files['a.didsa'] = _doc('a');
      f.files['other.didsa'] = _doc('other', [_places('a', 'a.didsa')]);
      f.files['unlisted.didsa'] = _doc('unlisted', [_places('a', 'a.didsa')]);
      final found = await filesPlacing(
        f,
        f.root,
        const [PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: '')],
        sessionPaths: {'a.didsa'},
        listed: const ['a.didsa', 'other.didsa'],
      );
      expect(found, ['other.didsa'], reason: 'only what the given listing holds');
    });

    test('a move that fails puts the others back and says why', () async {
      final f = _Folder();
      f.files['a.didsa'] = _doc('a');
      f.files['b.didsa'] = _doc('b');
      f.files['other.didsa'] = _doc('other', [_places('a', 'a.didsa')]);
      f.failRenameTo.add('d.didsa');
      final outcome = await applyFileRenames(
        f,
        f.root,
        const [
          PendingFileRename(partId: 'a', fromPath: 'a.didsa', toPath: 'c.didsa'),
          PendingFileRename(partId: 'b', fromPath: 'b.didsa', toPath: 'd.didsa'),
        ],
        sessionPaths: {'c.didsa', 'd.didsa'},
      );
      expect(outcome.ok, isFalse);
      expect(outcome.error, 'Permission denied');
      expect(f.files.keys.toSet(), {'a.didsa', 'b.didsa', 'other.didsa'}, reason: 'the first file went back to its name');
      expect(_refs(f, 'other.didsa'), ['a.didsa'], reason: 'nothing was rewritten');
    });
  });
}
