/// Assembly support Phase 15 (`docs/assembly-scope.md` §6): the pure
/// correctness step behind `AssemblyDocumentClient.saveAll` - not named in
/// the roadmap's own one-paragraph brief, but required. `savePart`
/// (`assembly_document_client.dart`) just re-exports whatever
/// `Occurrence.external_ref` is currently stored server-side, which for a
/// Part merged in via "Add Component"/"Create Component…" is still a bare
/// picked-file display name or `null` (`add_component.dart`'s own doc
/// comment on why it can't know a real project-relative path at merge
/// time). Writing every Part's file with that stale/missing `external_ref`
/// would produce files whose cross-references silently fail to resolve on
/// a later `AssemblyGraphComposer.compose` - i.e. Save All would look like
/// it worked but produce an assembly that can't actually be reopened.
library;

import 'relative_path.dart' show nativeBaseNameKey;

/// Rewrites every Occurrence's own `external_ref` across every Part in
/// [documentPayload] (a full-session `DocumentApiClient.exportNative()`
/// snapshot, no `partId`) to the now-fully-known root-relative path of
/// whichever Part its `resolved_part_id` names, per [relativePathByPartId].
/// An Occurrence whose `resolved_part_id` has no entry in
/// [relativePathByPartId] yet (a Part Save All hasn't been given a path
/// for) is left exactly as it was - never cleared, never guessed.
Map<String, dynamic> stampExternalRefs({
  required Map<String, dynamic> documentPayload,
  required Map<String, String> relativePathByPartId,
}) {
  final document = documentPayload['document'];
  if (document is! Map) return documentPayload;
  final parts = (document['parts'] as List?) ?? const [];

  final stampedParts = [
    for (final partRaw in parts)
      if (partRaw is Map<String, dynamic>)
        {
          ...partRaw,
          'occurrences': [
            for (final occurrenceRaw in (partRaw['occurrences'] as List?) ?? const [])
              if (occurrenceRaw is Map<String, dynamic>)
                _stampOccurrence(occurrenceRaw, relativePathByPartId)
              else
                occurrenceRaw,
          ],
        }
      else
        partRaw,
  ];

  return {
    ...documentPayload,
    'document': {
      ...document,
      'parts': stampedParts,
    },
  };
}

Map<String, dynamic> _stampOccurrence(
  Map<String, dynamic> occurrence,
  Map<String, String> relativePathByPartId,
) {
  final resolvedPartId = occurrence['resolved_part_id'] as String?;
  final relativePath = resolvedPartId == null ? null : relativePathByPartId[resolvedPartId];
  if (relativePath == null) return occurrence;
  return {
    ...occurrence,
    'external_ref': relativePath,
  };
}

/// Bug report 2026-12-18 (W1): the Parts that belong to the project whose root is [rootPartId] in [documentPayload] (a full-session
/// `exportNative()` snapshot): the root itself plus every Part reachable through Occurrences' `resolved_part_id`, at any depth.
/// Cycles are safe. The backend session can hold other Parts (AI Modelling's Assembly mode adds to the session run after run), and
/// Save / Save All must never write those: one of them given the open assembly's file name overwrote it. A root that is not in
/// the payload gives just `{rootPartId}`.
Set<String> projectPartIds(Map<String, dynamic> documentPayload, String rootPartId) {
  final document = documentPayload['document'];
  final parts = document is Map ? document['parts'] : null;
  final placed = <String, List<String>>{};
  for (final part in parts is List ? parts : const []) {
    if (part is! Map || part['id'] is! String) continue;
    placed[part['id'] as String] = [
      for (final occurrence in (part['occurrences'] as List?) ?? const [])
        if (occurrence is Map && occurrence['resolved_part_id'] is String) occurrence['resolved_part_id'] as String,
    ];
  }
  final reached = <String>{rootPartId};
  final pending = [rootPartId];
  while (pending.isNotEmpty) {
    for (final child in placed[pending.removeLast()] ?? const <String>[]) {
      if (reached.add(child)) pending.add(child);
    }
  }
  return reached;
}

/// [documentPayload] cut down to the Parts in [keepPartIds], with [rootPartId] as its root: what "Open Assembly" imports after an
/// AI Modelling run, so the session holds that assembly's tree and nothing else (and the backend's root, which a paired headset
/// reads, is the assembly). The legacy top-level `hidden_feature_ids` (the old root's) is dropped; sketches are kept as they are
/// (one no Part uses is harmless).
Map<String, dynamic> onlyProjectParts(
  Map<String, dynamic> documentPayload,
  Set<String> keepPartIds, {
  required String rootPartId,
}) {
  final document = documentPayload['document'];
  if (document is! Map) return documentPayload;
  final parts = (document['parts'] as List?) ?? const [];
  return {
    for (final entry in documentPayload.entries)
      if (entry.key != 'hidden_feature_ids' && entry.key != 'document') entry.key: entry.value,
    'document': {
      ...document,
      'root_part_id': rootPartId,
      'parts': [
        for (final part in parts)
          if (part is Map && keepPartIds.contains(part['id'])) part,
      ],
    },
  };
}

/// Bug report 2026-12-18 (W1): two Part ids in [relativePathByPartId] whose files would be the same one (compared like the Open
/// list compares names: `nativeBaseNameKey`), or null when every Part has its own file. Save All writes nothing when this is
/// not null: the second write would silently replace the first.
({String firstPartId, String secondPartId, String relativePath})? findSharedFile(Map<String, String> relativePathByPartId) {
  final ownerByKey = <String, String>{};
  for (final entry in relativePathByPartId.entries) {
    final key = nativeBaseNameKey(entry.value);
    final owner = ownerByKey[key];
    if (owner != null) return (firstPartId: owner, secondPartId: entry.key, relativePath: entry.value);
    ownerByKey[key] = entry.key;
  }
  return null;
}

/// One Part's own `AssemblyDocumentClient.savePart` write failing during a
/// `saveAll` run (a revoked SAF grant, disk full) - collected rather than
/// aborting every other Part's own write.
class PartSaveFailure {
  PartSaveFailure({required this.partId, required this.relativePath, required this.message});

  final String partId;
  final String relativePath;
  final String message;
}

/// What the user chose when Save All found files that changed on disk since this session read them (decision S0-8).
enum ChangedOnDiskChoice {
  /// Write every file, the changed ones included.
  overwrite,

  /// Write the others and leave the changed files as they are on disk.
  skipChanged,

  /// Write nothing.
  cancel,
}

/// `AssemblyDocumentClient.saveAll`'s own result - every relative path that
/// was actually written, plus every one that failed (see [PartSaveFailure]).
class SaveAllResult {
  SaveAllResult({
    required this.savedRelativePaths,
    required this.failures,
    this.queuedRelativePaths = const [],
    this.skippedRelativePaths = const [],
    this.cancelled = false,
  });

  final List<String> savedRelativePaths;
  final List<PartSaveFailure> failures;

  /// A server project saved while the store could not be reached: written to this device's queue, sent on the next sync. These are
  /// not in [savedRelativePaths].
  final List<String> queuedRelativePaths;

  /// Files left alone because they changed on disk and the user chose to skip them.
  final List<String> skippedRelativePaths;

  /// The user cancelled at the "changed on disk" question: nothing was written.
  final bool cancelled;

  bool get hasFailures => failures.isNotEmpty;
}

/// Review of W2–W6 together: the Parts in [documentPayload] (a full-session export) whose own file would reference another Part
/// under a file name [pathByPartId] no longer gives it: an Occurrence's `external_ref` differs (by [nativeBaseNameKey]) from the
/// path its `resolved_part_id` is being saved under. Such a Part must be written too, or its file keeps pointing at the old file
/// (two Parts that shared one file: the renamed one's parent would still open the other's content). Parts placing only Parts with
/// no path in [pathByPartId] are not listed.
Set<String> partsWithStaleRefs(Map<String, dynamic> documentPayload, Map<String, String> pathByPartId) {
  final document = documentPayload['document'];
  final parts = document is Map ? document['parts'] : null;
  final stale = <String>{};
  for (final part in parts is List ? parts : const []) {
    if (part is! Map || part['id'] is! String) continue;
    for (final occurrence in (part['occurrences'] as List?) ?? const []) {
      if (occurrence is! Map) continue;
      final path = pathByPartId[occurrence['resolved_part_id']];
      if (path == null) continue;
      final ref = occurrence['external_ref'];
      if (ref is! String || nativeBaseNameKey(ref) != nativeBaseNameKey(path)) stale.add(part['id'] as String);
    }
  }
  return stale;
}
