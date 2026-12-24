/// A saved design (`.didsa`) to print: the file, and those its assembly places, put into one document for the server to read. Nothing is
/// opened and nothing is written.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:path/path.dart' as p;

import '../assembly/assembly_graph_composer.dart';
import '../assembly/native_file_shape.dart';
import '../assembly/project_file_index.dart' show rootPartIdOf;
import '../assembly/relative_path.dart' show validateProjectRelativePath;
import '../storage/file_cache.dart';
import '../storage/file_handle.dart';
import '../storage/project_root.dart';
import '../storage/storage_service.dart';

/// [missing] are the files that were not found, as the assembly names them, from the project's folder.
typedef GatheredDesign = ({String json, List<String> missing});

/// A path as an assembly may write it, on any system and with any of the endings a design has had.
String _key(String path) => p.posix.withoutExtension(p.posix.normalize(path.replaceAll(r'\', '/')));

/// Of the files that are missing, those to ask for at once: no two of one name, so that it is clear which one a chosen file is.
List<String> askFirst(List<String> missing) => [...{for (final one in missing.reversed) p.posix.basename(_key(one)): one}.values].reversed.toList();

/// Which of the files that were [asked] for each of these is, by its name. One that is none of them goes by its own name.
Map<String, String> tieChosen(List<String> asked, List<({String path, String name})> chosen) => {
      for (final one in chosen)
        asked.length == 1 && chosen.length == 1 ? asked.single : asked.firstWhere((ref) => p.posix.basename(_key(ref)) == _key(one.name), orElse: () => one.name): one.path,
    };

/// Looks for the other files among [chosen] first (by the assembly's name for each), then beside [path] and in the folders above it, and in the project
/// that was used last ([project]): an assembly names its files from the project's folder. Where several differ and nothing says which it is, it
/// counts as missing: the wrong part must not be printed without a word.
Future<GatheredDesign> gatherDesign(String path, String name, {Map<String, String> chosen = const {}, StorageService? project}) async {
  if (await _bundle(path) case final whole?) return (json: whole, missing: const <String>[]);
  final storage = _Gathered(name, path, chosen, project);
  final ComposedAssemblyGraph composed;
  try {
    composed = await AssemblyGraphComposer(storageService: storage, fileCache: _NoCache()).compose(_Gathered.root, name, acceptLikely: true);
  } on FormatException catch (e) {
    // The composer's own say which file and why. With a source it is about a character somewhere in it.
    if (e.source == null) rethrow;
    throw const FormatException('It is damaged, or not a DIDSA file.');
  } on TypeError {
    throw const FormatException('It is damaged, or not a DIDSA file.');
  }
  final parts = ((composed.documentPayload['document'] as Map)['parts'] as List).cast<Map<String, dynamic>>(), there = {for (final part in parts) part['id']};
  final missing = {
    for (final part in parts)
      for (final placed in (part['occurrences'] as List? ?? const []).cast<Map<String, dynamic>>())
        if (placed['suppressed'] != true && !there.contains(placed['resolved_part_id']))
          if (placed['external_ref'] case final String ref) ref,
  };
  return (json: jsonEncode(composed.documentPayload), missing: [...missing]);
}

/// The file as it is, if it is an old one that holds a whole session: all its parts are in it already.
Future<String?> _bundle(String path) async {
  try {
    final text = utf8.decode(await File(path).readAsBytes());
    return switch (jsonDecode(text)) {
      final Map<String, dynamic> whole when whole['document'] is Map && isBundleShapedNativeFile(whole) => text,
      _ => null,
    };
  } on FormatException {
    return null; // said better by who reads it next
  } on TypeError {
    return null;
  }
}

class _NoCache extends FileCache {
  @override
  Future<CachedFile?> get(ProjectRoot root, String relativePath) async => null;

  @override
  Future<void> put(ProjectRoot root, String relativePath, Uint8List bytes, {DateTime? lastKnownModified, int? serverVersion}) async {}
}

/// The files as if they were one folder. It can only be read.
class _Gathered implements StorageService {
  _Gathered(this._own, this._path, this._chosen, this._project);

  static const DesktopProjectRoot root = DesktopProjectRoot('');

  /// How far above the file the project's folder may be.
  static const int _mostFolders = 8;

  final String _own, _path;
  final Map<String, String> _chosen;
  final StorageService? _project;
  late final String _folder = p.dirname(p.absolute(_path));
  late final Map<String, String> _chosenByKey = {for (final MapEntry(:key, :value) in _chosen.entries) _key(key): value};
  Future<ProjectRoot?>? _projectRoot;

  /// What the files that were read say of those they place: the ids of the part in it. More than one when they do not agree.
  final Map<String, Set<String>> _ids = {};

  /// Once found, or not, it stays so: the composer asks more than once.
  final Map<String, FileHandle?> _found = {};

  /// Where several differ. Then a file with another ending is not it either.
  final Set<String> _unclear = {};

  @override
  Future<FileHandle?> resolve(ProjectRoot root, String relativePath) async {
    if (relativePath == _own) return _at(relativePath, _path);
    final key = _key(relativePath);
    if (_chosenByKey[key] case final path?) return _at(relativePath, path);
    if (_unclear.contains(key) || validateProjectRelativePath(relativePath) != null) return null;
    if (!_found.containsKey(relativePath)) _found[relativePath] = await _look(relativePath, key);
    return _found[relativePath];
  }

  FileHandle _at(String relativePath, String path) => DesktopFileHandle(root: root, relativePath: relativePath, path: path);

  Future<FileHandle?> _look(String relativePath, String key) async {
    final (:files, :sure) = await _candidates(relativePath);
    if (files.length < 2) return files.firstOrNull;
    final ids = _ids[key] ?? const {}, read = <(FileHandle, Uint8List?)>[];
    for (final file in files) {
      try {
        read.add((file, await _bytes(file)));
      } on StorageException {
        read.add((file, null)); // it may be the one
      }
    }
    final right = [for (final one in read) if (one.$2 case final bytes? when ids.contains(rootPartIdOf(_decoded(bytes)))) one];
    if (sure && (right.isEmpty || identical(right.first.$1, files.first))) return files.first;
    final these = right.isEmpty ? read : right, first = these.first.$2;
    if (first != null && these.every((one) => listEquals(one.$2, first))) return these.first.$1;
    _unclear.add(key);
    return null;
  }

  /// Every file that [relativePath] could be. When [sure], the first is where it should be: the design lies in the project used last, whose folder
  /// its paths count from.
  Future<({List<FileHandle> files, bool sure})> _candidates(String relativePath) async {
    FileHandle? inProject;
    var within = false;
    if (_project case final project?) {
      try {
        final used = await (_projectRoot ??= project.lastUsedProjectRoot());
        within = used is DesktopProjectRoot && (p.equals(used.path, _folder) || p.isWithin(used.path, _folder));
        if (used != null) inProject = await project.resolve(used, relativePath);
      } catch (_) {} // it is only one more place to look
    }
    final files = <FileHandle>[if (within && inProject != null) inProject];
    var folder = _folder;
    for (var i = 0; i < _mostFolders; i++) {
      final path = p.joinAll([folder, ...relativePath.split(RegExp(r'[/\\]'))]);
      if (await File(path).exists()) files.add(_at(relativePath, path));
      final above = p.dirname(folder);
      if (above == folder) break;
      folder = above;
    }
    if (!within && inProject != null) files.add(inProject);
    return (files: files, sure: within && inProject != null);
  }

  static Object? _decoded(Uint8List bytes) {
    try {
      return jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
  }

  Future<Uint8List> _bytes(FileHandle handle) async {
    if (!identical(handle.root, root)) return _project!.readFile(handle);
    try {
      return await File((handle as DesktopFileHandle).path).readAsBytes();
    } on IOException catch (e) {
      throw StorageException("Couldn't read ${handle.relativePath}", cause: e);
    }
  }

  @override
  Future<Uint8List> readFile(FileHandle handle) async {
    final bytes = await _bytes(handle);
    if (_decoded(bytes) case {'document': {'parts': final List parts}}) {
      for (final part in parts) {
        if (part case {'occurrences': final List placed}) {
          for (final one in placed) {
            if (one case {'external_ref': final String ref}) {
              if (one['ref_part_id'] ?? one['resolved_part_id'] case final String id when id.isNotEmpty) (_ids[_key(ref)] ??= {}).add(id);
            }
          }
        }
      }
    }
    return bytes;
  }

  @override
  Future<DateTime?> lastModified(FileHandle handle) async => null;

  @override
  Future<bool> exists(FileHandle handle) async => true;

  /// Only those given: a search by what is in them must not go through a whole disk.
  @override
  Future<List<String>> listFiles(ProjectRoot root, {String? extensionFilter}) async => [_own, ..._chosen.keys];

  @override
  bool supportsCommit(ProjectRoot root) => false;

  @override
  Future<ProjectRoot?> lastUsedProjectRoot() async => null;

  Never _onlyRead() => throw StorageException('These files are only read.');

  @override
  Future<ProjectRoot> pickOrCreateProjectRoot({String suggestedName = ''}) async => _onlyRead();

  @override
  Future<FileHandle> writeFile(ProjectRoot root, String relativePath, Uint8List bytes, {int? baseVersion}) async => _onlyRead();

  @override
  Future<CommitOutcome> commit(ProjectRoot root, List<FileChange> changes, {String? message}) async => _onlyRead();

  @override
  Future<FileHandle> renameFile(ProjectRoot root, String relativePath, String newFileName) async => _onlyRead();
}
