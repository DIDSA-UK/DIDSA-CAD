/// AI Modelling multi-part/assembly overhaul, Phase C
/// (`docs/ai-modelling/13-multi-part-assembly-overhaul.md`): the naming
/// convention for an AI-recognized sub-part's auto-proposed filename - a
/// type prefix (the LLM's own choice, e.g. "PLATE"/"TUBE"/"SHS", never a
/// fixed enum this file hardcodes) plus a zero-padded sequence number,
/// scanning whatever's already on disk to avoid a collision (e.g.
/// `PLATE_001`, `PLATE_002`, `TUBE_001`). No prior art for this existed
/// anywhere in this codebase before this phase (confirmed by a broad grep
/// during planning) - this is a new, small, pure convention, not a reuse of
/// an existing one.
///
/// Deliberately pure/no `dart:io` dependency, same discipline
/// `relative_path.dart` already established for this exact reason (directly
/// unit-testable, no fake filesystem needed). The caller supplies the
/// existing relative paths (`StorageService.listFiles`) and gets back a
/// candidate name only - per this overhaul's own locked "save gate"
/// decision, nothing here writes anything or claims the name; a human still
/// confirms/edits it before any `StorageService.writeFile` call.
library;

/// Matches `<prefix>_<digits>` (case-insensitive on the prefix, e.g. both
/// `PLATE_003` and `plate_003` count against the `PLATE` prefix) as the
/// base name of a path, ignoring any directory/extension.
final RegExp _sequencedNamePattern = RegExp(r'^(.+)_(\d+)$');

/// Returns the next available `<typePrefix>_<sequence>` name (zero-padded
/// to [padWidth] digits) that doesn't collide with anything already present
/// in [existingRelativePaths] - the lowest unused sequence number for that
/// prefix, starting at 1. [typePrefix] is sanitized to uppercase
/// alphanumerics/underscores only (spaces/punctuation collapsed to `_`), so
/// a loosely-formatted LLM-proposed prefix (e.g. "mounting plate") still
/// produces a clean, conventional name ("MOUNTING_PLATE").
///
/// The returned string is a bare name with no extension and no directory -
/// callers combine it with `relative_path.dart`'s `withDefaultExtension`
/// and whatever subdirectory the project uses.
///
/// Bug report 2026-12-18, W3: [fileNamePrefix] / [fileNameSuffix] are optional project information wrapped around the
/// name (`P1234-` and `-A` give `P1234-PLATE_001-A`). The sequence counts only existing names that carry the **same**
/// affixes (compared case-insensitively), so `P1234-PLATE_003-A` does not advance a plain `PLATE_` run and vice versa.
String nextAvailablePartName(
  List<String> existingRelativePaths, {
  required String typePrefix,
  int padWidth = 3,
  String fileNamePrefix = '',
  String fileNameSuffix = '',
}) {
  final prefix = _sanitizeTypePrefix(typePrefix);
  final before = fileNamePrefix.trim();
  final after = fileNameSuffix.trim();
  var maxSequence = 0;
  for (final path in existingRelativePaths) {
    var baseName = _baseNameWithoutExtension(path);
    if (before.isNotEmpty) {
      if (!baseName.toLowerCase().startsWith(before.toLowerCase())) continue;
      baseName = baseName.substring(before.length);
    }
    if (after.isNotEmpty) {
      if (!baseName.toLowerCase().endsWith(after.toLowerCase())) continue;
      baseName = baseName.substring(0, baseName.length - after.length);
    }
    final match = _sequencedNamePattern.firstMatch(baseName);
    if (match == null) continue;
    if (_sanitizeTypePrefix(match.group(1)!) != prefix) continue;
    final sequence = int.tryParse(match.group(2)!);
    if (sequence != null && sequence > maxSequence) maxSequence = sequence;
  }
  final nextSequence = maxSequence + 1;
  return '$before${prefix}_${nextSequence.toString().padLeft(padWidth, '0')}$after';
}

/// Public form of the sanitizing `nextAvailablePartName` applies to a type
/// prefix, so other code can compare prefixes the same way.
String sanitizePartTypePrefix(String raw) => _sanitizeTypePrefix(raw);

String _sanitizeTypePrefix(String raw) {
  final upper = raw.trim().toUpperCase();
  final collapsed = upper.replaceAll(RegExp(r'[^A-Z0-9]+'), '_');
  return collapsed.replaceAll(RegExp(r'^_+|_+$'), '');
}

String _baseNameWithoutExtension(String relativePath) {
  final lastSlash = relativePath.lastIndexOf(RegExp(r'[/\\]'));
  final fileName = lastSlash < 0 ? relativePath : relativePath.substring(lastSlash + 1);
  final dot = fileName.lastIndexOf('.');
  return dot <= 0 ? fileName : fileName.substring(0, dot);
}
