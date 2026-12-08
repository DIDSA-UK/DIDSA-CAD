/// Rename file... (Phase D, D7; `docs/assembly-tree-overhaul-scope.md` 14.6 D7): the pure rules behind renaming a placed Part's file
/// (or the document's own) from the assembly tree. The screen (`part_screen.dart`) holds the state and the dialog; this file holds what
/// can be tested without a screen: which names are refused, how another file's references are repointed, and in what order waiting
/// files are moved so two of them can swap names.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../storage/native_file_listing.dart';
import '../storage/project_root.dart';
import '../storage/storage_service.dart';
import 'relative_path.dart';

/// A file moved by Rename file... that Save has not moved yet: the Part's file is still at [fromPath] on disk, and the session already
/// uses [toPath] (`_relativePathByPartId`).
class PendingFileRename {
  const PendingFileRename({required this.partId, required this.fromPath, required this.toPath});

  final String partId;

  /// Where the file is on disk now (the path before the first of the Part's waiting renames).
  final String fromPath;

  /// Where the next Save moves it.
  final String toPath;

  PendingFileRename movedTo(String path) => PendingFileRename(partId: partId, fromPath: fromPath, toPath: path);
}

/// The file name [typed] means for the file now at [currentPath]: a name with no native extension keeps the file's own (a legacy
/// `.DIDSAprt` stays one), as Rename always did.
String fileNameFor(String typed, String currentPath) {
  final name = typed.trim();
  return hasNativeExtension(name) ? name : '$name${nativeExtensionOf(currentPath)}';
}

/// What [fileNameProblem] says for a name the file already has.
const String kAlreadyItsName = 'That is already its name';

/// Characters a file name may not hold on one of the platforms the app runs on.
final RegExp _badFileNameCharacters = RegExp(r'[\\/:*?"<>|\x00-\x1f]');

/// Why [typed] cannot be the new file name of the Part whose file is now at [currentPath], or null when it can. Empty means nothing
/// to say yet (a blank field).
///
/// A name is **taken** when another file has it in the same folder (either native extension, as the other name checks compare):
/// [filesOnDisk] are the files in the project folder, [pending] the renames waiting for the next Save, and [sessionPaths] the paths
/// the session's other Parts will write (a file not on disk yet). A file that a waiting rename is moving away does not hold its
/// old name: that is how two files swap (rename the first to a spare name, the second to the first's old name, the first again).
String? fileNameProblem(
  String typed, {
  required String partId,
  required String currentPath,
  required Iterable<String> filesOnDisk,
  required Iterable<PendingFileRename> pending,
  required Map<String, String> sessionPaths,
}) {
  final name = typed.trim();
  if (name.isEmpty) return '';
  if (_badFileNameCharacters.hasMatch(name)) return 'A file name cannot hold / \\ : * ? " < > |';
  if (name.startsWith('.')) return 'A file name cannot start with a dot';
  final full = fileNameFor(name, currentPath);
  if (stripNativeExtension(full).trim().isEmpty) return 'Give the file a name';
  final target = siblingRelativePath(currentPath, full);
  // D7-3: the exact name: a change of letter case alone is a rename (the name key is lower case, so the folder checks below leave the
  // file's own name out). Checked first, so a waiting case-only rename is not offered again.
  if (stripNativeExtension(target) == stripNativeExtension(currentPath)) return kAlreadyItsName;
  final own = pending.where((p) => p.partId == partId).firstOrNull;
  // Back to the name it has on disk: it cancels the waiting rename, unless another waiting rename has taken that name meanwhile (it was
  // free while this file was leaving it).
  if (own != null && nativeBaseNameKey(target) == nativeBaseNameKey(own.fromPath)) {
    final claimed = [
      for (final p in pending)
        if (p.partId != partId) p.toPath,
      for (final entry in sessionPaths.entries)
        if (entry.key != partId) entry.value,
    ];
    return findNativeNameCollision(target, claimed) == null ? null : 'Another rename waiting for Save already uses that name';
  }
  final leaving = {for (final p in pending) p.fromPath};
  final ownPaths = {currentPath, if (own != null) own.fromPath};
  final taken = <String>[
    for (final file in filesOnDisk)
      if (!leaving.contains(file) && !ownPaths.contains(file)) file,
    for (final p in pending)
      if (p.partId != partId) p.toPath,
    for (final entry in sessionPaths.entries)
      if (entry.key != partId) entry.value,
  ];
  final clash = findNativeNameCollision(target, taken);
  if (clash == null) return null;
  return pending.any((p) => p.partId != partId && nativeBaseNameKey(p.toPath) == nativeBaseNameKey(target))
      ? 'Another rename waiting for Save already uses that name'
      : 'A file called ${clash.split('/').last} is already in that folder';
}

/// [document] (a decoded native file) with every occurrence that places a renamed Part pointing at its new path: those whose
/// `ref_part_id` is a renamed Part's id (that Part's [PendingFileRename.toPath]), else those whose `external_ref` is a renamed file's old
/// path. All the renames are applied to the file as it was, in one pass, so two files that swap names do not undo each other. Null when
/// nothing in it places a renamed Part (the file is left as it is).
Map<String, dynamic>? repointReferences(Map<String, dynamic> document, List<PendingFileRename> renames) {
  final doc = document['document'];
  if (doc is! Map || doc['parts'] is! List) return null;
  final byId = {for (final r in renames) r.partId: r.toPath};
  final byPath = {for (final r in renames) r.fromPath: r.toPath};
  var changed = false;
  final parts = <Object?>[];
  for (final part in doc['parts'] as List) {
    if (part is! Map || part['occurrences'] is! List) {
      parts.add(part);
      continue;
    }
    final occurrences = <Object?>[];
    for (final occurrence in part['occurrences'] as List) {
      final id = occurrence is Map ? occurrence['ref_part_id'] : null;
      final path = occurrence is Map ? occurrence['external_ref'] : null;
      final target = (id is String ? byId[id] : null) ?? (path is String ? byPath[path] : null);
      if (occurrence is Map && target != null && path != target) {
        changed = true;
        occurrences.add({...occurrence, 'external_ref': target});
      } else {
        occurrences.add(occurrence);
      }
    }
    parts.add({...part, 'occurrences': occurrences});
  }
  if (!changed) return null;
  return {
    ...document,
    'document': {...doc, 'parts': parts},
  };
}

/// The other files in the project folder that place a renamed Part and would have to change ([repointReferences] would rewrite them):
/// each native file that is not one of [sessionPaths] (the session's own Parts are written by Save itself). A file that cannot be read
/// or is not a native file is left out. Paths in order.
///
/// E3 (D7-2): [listed] is the folder's native files when the caller has listed it already (Rename file... lists it once, for the name
/// check too); null lists it here. The files are read in parallel (on a server project each read is a download).
Future<List<String>> filesPlacing(
  StorageService storage,
  ProjectRoot root,
  List<PendingFileRename> renames, {
  required Set<String> sessionPaths,
  List<String>? listed,
}) async {
  final List<String> paths;
  try {
    paths = (listed ?? await storage.listNativeFiles(root))
        .where((p) => !sessionPaths.contains(p) && !p.split('/').any((s) => s.startsWith('.')))
        .toList()
      ..sort();
  } on StorageException {
    return [];
  }
  // In parallel, at most [_kParallelReads] at a time (a server project downloads each).
  final places = <bool>[];
  for (var i = 0; i < paths.length; i += _kParallelReads) {
    places.addAll(await Future.wait(paths.skip(i).take(_kParallelReads).map((path) async {
      final document = await _readDocument(storage, root, path);
      return document != null && repointReferences(document, renames) != null;
    })));
  }
  return [
    for (var i = 0; i < paths.length; i++)
      if (places[i]) paths[i],
  ];
}

const int _kParallelReads = 8;

/// D7-3: whether [rename] changes only the letter case of the file's name (`Bracket.didsa` to `bracket.didsa`). On a case-insensitive
/// file system the new name finds the file itself, so [applyFileRenames] moves it through a spare name.
bool isCaseOnlyRename(PendingFileRename rename) =>
    stripNativeExtension(rename.toPath) != stripNativeExtension(rename.fromPath) && nativeBaseNameKey(rename.toPath) == nativeBaseNameKey(rename.fromPath);

Future<Map<String, dynamic>?> _readDocument(StorageService storage, ProjectRoot root, String path) async {
  try {
    final handle = await storage.resolve(root, path);
    if (handle == null) return null;
    final decoded = jsonDecode(utf8.decode(await storage.readFile(handle)));
    return decoded is Map<String, dynamic> ? decoded : null;
  } on StorageException {
    return null;
  } on FormatException {
    return null;
  }
}

/// What [applyFileRenames] did.
class FileRenameOutcome {
  const FileRenameOutcome({this.moved = const {}, this.rewritten = const [], this.error, this.rewriteErrors = const []});

  /// Part id -> the path its file is at now, for every file moved.
  final Map<String, String> moved;

  /// The other files whose references were rewritten.
  final List<String> rewritten;

  /// Why the moves stopped: the files already moved were put back, so nothing is half done (null when all went).
  final String? error;

  /// Other files that could not be rewritten (their references find the moved file by id the next time they are opened).
  final List<String> rewriteErrors;

  bool get ok => error == null;
}

/// Moves each waiting file ([pending]) and rewrites the other files in the folder that place it, in one go (the Save that follows
/// writes the session's own Parts).
///
/// **Two steps** when a file's new name is another waiting file's old one (a swap, or a chain): every file first goes to a temporary
/// name, then to its new one. A move that fails puts back the files already moved (best effort) and stops: [FileRenameOutcome.error]
/// says why, and the moved-files rule (finding a file by its id) finds anything that could not be put back.
Future<FileRenameOutcome> applyFileRenames(
  StorageService storage,
  ProjectRoot root,
  List<PendingFileRename> pending, {
  required Set<String> sessionPaths,
}) async {
  if (pending.isEmpty) return const FileRenameOutcome();
  // D7-3: a case-only rename also goes through a spare name (its new name is its own on a case-insensitive file system).
  // Names compared by their key: on a case-insensitive file system `B.didsa` is taken while `b.didsa` is still there.
  final fromKeys = {for (final p in pending) nativeBaseNameKey(p.fromPath)};
  final twoStep = (pending.length > 1 && pending.any((p) => fromKeys.contains(nativeBaseNameKey(p.toPath)))) || pending.any(isCaseOnlyRename);
  // Where each file is now, as it goes (what [putBack] reads).
  final at = {for (final p in pending) p.partId: p.fromPath};

  Future<void> move(PendingFileRename p, String toPath) async {
    await storage.renameFile(root, at[p.partId]!, toPath.split('/').last);
    at[p.partId] = toPath;
  }

  Future<String> spare(PendingFileRename p, int i) async {
    final extension = nativeExtensionOf(p.fromPath);
    var n = i;
    while (true) {
      final candidate = siblingRelativePath(p.fromPath, 'renaming-$n$extension');
      // By key (medium review): on a case-insensitive file system `Renaming-1` is taken by `renaming-1`.
      final key = nativeBaseNameKey(candidate);
      final used = pending.any((q) => nativeBaseNameKey(q.fromPath) == key || nativeBaseNameKey(q.toPath) == key);
      if (!used && await storage.resolve(root, candidate) == null) return candidate;
      n++;
    }
  }

  Future<void> putBack() async {
    for (final p in pending) {
      final original = p.fromPath;
      if (at[p.partId] == original) continue;
      try {
        await storage.renameFile(root, at[p.partId]!, original.split('/').last);
        at[p.partId] = original;
      } on StorageException {
        // Left where it is: the moved-files rule finds it by its id.
      }
    }
  }

  try {
    if (twoStep) {
      for (var i = 0; i < pending.length; i++) {
        await move(pending[i], await spare(pending[i], i + 1));
      }
    }
    for (final p in pending) {
      await move(p, p.toPath);
    }
  } on StorageException catch (e) {
    await putBack();
    return FileRenameOutcome(error: e.message);
  }

  final rewritten = <String>[];
  final rewriteErrors = <String>[];
  for (final path in await filesPlacing(storage, root, pending, sessionPaths: sessionPaths)) {
    try {
      final document = await _readDocument(storage, root, path);
      final next = document == null ? null : repointReferences(document, pending);
      if (next == null) continue;
      await storage.writeFile(root, path, Uint8List.fromList(utf8.encode(jsonEncode(next))));
      rewritten.add(path);
    } on StorageException {
      rewriteErrors.add(path);
    }
  }
  return FileRenameOutcome(moved: {for (final p in pending) p.partId: p.toPath}, rewritten: rewritten, rewriteErrors: rewriteErrors);
}
