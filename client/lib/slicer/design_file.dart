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

/// [missing] are the files that were not found, as the assembly names them, without their folders.
typedef GatheredDesign = ({String json, List<String> missing});

/// Looks for the other files among [more] first, then beside [path] and in the folders above it, and then in the project that was used last
/// ([project]): an assembly names its files from the project's folder. One of [more] may have come from anywhere, so its name is enough.
/// Where several files could be the one that is placed, and nothing says which, it counts as missing.
Future<GatheredDesign> gatherDesign(String path, String name, {List<({String path, String name})> more = const [], StorageService? project}) async {
  if (await _bundle(path) case final whole?) return (json: whole, missing: const <String>[]);
  final storage = _Gathered(name, {for (final one in more) one.name: one.path, name: path}, p.dirname(p.absolute(path)), project);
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
          if (placed['external_ref'] case final String ref) ref.split(RegExp(r'[/\\]')).last,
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
  _Gathered(this._own, this._given, this._folder, this._project);

  static const DesktopProjectRoot root = DesktopProjectRoot('');

  /// How far above the file the project's folder may be.
  static const int _mostFolders = 8;

  final String _own;
  final Map<String, String> _given;
  final String _folder;
  final StorageService? _project;
  Future<ProjectRoot?>? _projectRoot;

  /// Which file of the assembly a given one was used for by its name alone. A second one of that name, in another folder, is not it.
  final Map<String, String> _byName = {};

  /// What each file read so far says of those it places: the id of the part in it, by [_key]. None from an older file.
  final Map<String, String> _ids = {};

  static String _key(String path) => p.posix.withoutExtension(p.posix.normalize(path.replaceAll(r'\', '/')));

  @override
  Future<FileHandle?> resolve(ProjectRoot root, String relativePath) async {
    if (_given[relativePath] case final path?) return _at(relativePath, path);
    if (validateProjectRelativePath(relativePath) != null) return null;
    return await _choose(await _candidates(relativePath), _ids[_key(relativePath)]) ?? _byItsName(relativePath);
  }

  FileHandle _at(String relativePath, String path) => DesktopFileHandle(root: root, relativePath: relativePath, path: path);

  FileHandle? _byItsName(String relativePath) {
    final name = relativePath.split(RegExp(r'[/\\]')).last;
    return switch (_given[name]) {
      final path? when name != _own && _byName.putIfAbsent(name, () => relativePath) == relativePath => _at(relativePath, path),
      _ => null,
    };
  }

  /// Every file that [relativePath] could be. The first is sure when [sure]: the design lies in the project used last, whose folder it counts from.
  Future<({List<FileHandle> files, bool sure})> _candidates(String relativePath) async {
    FileHandle? inProject;
    var within = false;
    if (_project case final project?) {
      try {
        final used = await (_projectRoot ??= project.lastUsedProjectRoot());
        if (used != null) inProject = await project.resolve(used, relativePath);
        within = used is DesktopProjectRoot && (p.equals(used.path, _folder) || p.isWithin(used.path, _folder));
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

  /// The one with the part that is wanted. Not knowing which, none of several that differ: the wrong part must not be printed without a word.
  Future<FileHandle?> _choose(({List<FileHandle> files, bool sure}) found, String? id) async {
    final files = found.files;
    if (files.length < 2) return files.firstOrNull;
    final read = <(FileHandle, Uint8List)>[];
    for (final file in files) {
      try {
        read.add((file, await readFile(file)));
      } on StorageException {
        continue;
      }
    }
    if (id != null) {
      for (final (file, bytes) in read) {
        if (rootPartIdOf(_decoded(bytes)) == id) return file;
      }
    }
    if (found.sure) return files.first;
    return read.isNotEmpty && read.every((one) => listEquals(one.$2, read.first.$2)) ? read.first.$1 : null;
  }

  static Object? _decoded(Uint8List bytes) {
    try {
      return jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
  }

  @override
  Future<Uint8List> readFile(FileHandle handle) async {
    final Uint8List bytes;
    if (!identical(handle.root, root)) {
      bytes = await _project!.readFile(handle);
    } else {
      try {
        bytes = await File((handle as DesktopFileHandle).path).readAsBytes();
      } on IOException catch (e) {
        throw StorageException("Couldn't read ${handle.relativePath}", cause: e);
      }
    }
    if (_decoded(bytes) case {'document': {'parts': final List parts}}) {
      for (final part in parts) {
        if (part case {'occurrences': final List placed}) {
          for (final one in placed) {
            if (one case {'external_ref': final String ref}) {
              if (one['ref_part_id'] ?? one['resolved_part_id'] case final String id when id.isNotEmpty) _ids[_key(ref)] = id;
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
  Future<List<String>> listFiles(ProjectRoot root, {String? extensionFilter}) async => [..._given.keys];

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
