import 'relative_path.dart';

/// Bug report 2026-12-18 (W6): the pure rules of "Save all as copies" and of Save As of the root with "Keep working on the original".

/// The copy's relative path for [originalPath]: its folder kept, [prefix] + the original base name + [suffix] as the file name.
/// [originalPath] null (a Part with no file yet) uses [fallbackName].
String copyRelativePath(String? originalPath, {String prefix = '', String suffix = '', String fallbackName = 'Part'}) {
  final slash = originalPath == null ? -1 : originalPath.lastIndexOf('/');
  final folder = slash < 0 ? '' : originalPath!.substring(0, slash + 1);
  final file = originalPath == null ? fallbackName : originalPath.substring(slash + 1);
  // The file name is one segment whatever the prefix, suffix or Part name hold ([fileNameFromPartName]).
  return withDefaultExtension('$folder${fileNameFromPartName('${prefix.trim()}${stripNativeExtension(file)}${suffix.trim()}')}');
}

/// The Part ids of [placedByPart] (Part id -> the Part ids it places) reachable from [rootPartId], every Part before the Parts
/// that place it, so a file is written after the files it references. Safe against cycles.
List<String> childrenFirstPartIds(Map<String, List<String>> placedByPart, String rootPartId) {
  final order = <String>[];
  final seen = <String>{};
  void visit(String id) {
    if (!seen.add(id)) return;
    for (final child in placedByPart[id] ?? const <String>[]) {
      visit(child);
    }
    order.add(id);
  }

  visit(rootPartId);
  return order;
}

/// Save As of the root with "Keep working on the original": the copy of every Part gets a path of its own without asking.
/// The root takes [rootNewPath]. Another Part keeps its file name in another folder, and gets `_copy`, `_copy2`... in the same
/// folder, or when [existingFiles] (the destination's listing) already has the name: never a name any file there has, and never
/// one that two copies share.
Map<String, String> automaticCopyPaths({
  required String rootPartId,
  required String rootNewPath,
  required Map<String, String?> originalPathByPartId,
  required Map<String, String> partNameById,
  required Iterable<String> existingFiles,
  required bool sameFolder,
}) {
  final taken = <String>{
    for (final file in existingFiles) nativeBaseNameKey(file),
    // In the same folder the originals are in the listing already; this also covers a listing that could not be read.
    if (sameFolder)
      for (final path in originalPathByPartId.values)
        if (path != null) nativeBaseNameKey(path),
    nativeBaseNameKey(rootNewPath),
  };
  final result = <String, String>{rootPartId: rootNewPath};
  for (final entry in originalPathByPartId.entries) {
    if (entry.key == rootPartId) continue;
    final fallback = partNameById[entry.key] ?? 'Part';
    var candidate = copyRelativePath(entry.value, fallbackName: fallback);
    if (taken.contains(nativeBaseNameKey(candidate))) {
      var n = 1;
      do {
        candidate = copyRelativePath(entry.value, suffix: n == 1 ? '_copy' : '_copy$n', fallbackName: fallback);
        n++;
      } while (taken.contains(nativeBaseNameKey(candidate)));
    }
    taken.add(nativeBaseNameKey(candidate));
    result[entry.key] = candidate;
  }
  return result;
}
