/// A saved design (`.didsa`) to print: the file, and those its assembly places, put into one document for the server to read. Nothing is
/// opened and nothing is written.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../assembly/assembly_graph_composer.dart';
import '../assembly/relative_path.dart' show validateProjectRelativePath;
import '../storage/file_cache.dart';
import '../storage/file_handle.dart';
import '../storage/project_root.dart';
import '../storage/storage_service.dart';

/// [missing] are the files that were not found, as the assembly names them, without their folders.
typedef GatheredDesign = ({String json, List<String> missing});

/// Looks for the other files among [more] first, then beside [path] and in the folders above it, and then in the project that was used last
/// ([project]): an assembly names its files from the project's folder.
Future<GatheredDesign> gatherDesign(String path, String name, {List<({String path, String name})> more = const [], StorageService? project}) async {
  final storage = _Gathered({for (final one in more) one.name: one.path, name: path}, p.dirname(p.absolute(path)), project);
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

class _NoCache extends FileCache {
  @override
  Future<CachedFile?> get(ProjectRoot root, String relativePath) async => null;

  @override
  Future<void> put(ProjectRoot root, String relativePath, Uint8List bytes, {DateTime? lastKnownModified, int? serverVersion}) async {}
}

/// The files as if they were one folder. It can only be read.
class _Gathered implements StorageService {
  _Gathered(this._given, this._folder, this._project);

  static const DesktopProjectRoot root = DesktopProjectRoot('');

  /// How far above the file the project's folder may be.
  static const int _mostFolders = 8;

  final Map<String, String> _given;
  final String _folder;
  final StorageService? _project;
  Future<ProjectRoot?>? _projectRoot;

  @override
  Future<FileHandle?> resolve(ProjectRoot root, String relativePath) async {
    FileHandle found(String path) => DesktopFileHandle(root: _Gathered.root, relativePath: relativePath, path: path);
    if (_given[relativePath] case final path?) return found(path);
    if (validateProjectRelativePath(relativePath) != null) return null;
    var folder = _folder;
    for (var i = 0; i < _mostFolders; i++) {
      final path = p.joinAll([folder, ...relativePath.split(RegExp(r'[/\\]'))]);
      if (await File(path).exists()) return found(path);
      final above = p.dirname(folder);
      if (above == folder) break;
      folder = above;
    }
    final project = _project;
    if (project == null) return null;
    try {
      final used = await (_projectRoot ??= project.lastUsedProjectRoot());
      return used == null ? null : await project.resolve(used, relativePath);
    } catch (_) {
      return null; // it is only one more place to look
    }
  }

  @override
  Future<Uint8List> readFile(FileHandle handle) async {
    if (!identical(handle.root, root)) return _project!.readFile(handle);
    try {
      return await File((handle as DesktopFileHandle).path).readAsBytes();
    } on IOException catch (e) {
      throw StorageException("Couldn't read ${handle.relativePath}", cause: e);
    }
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
