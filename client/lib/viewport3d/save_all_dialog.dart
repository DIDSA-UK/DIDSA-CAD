import 'package:material_ui/material_ui.dart';

import '../assembly/relative_path.dart';

/// Bug report 2026-12-18 (W2): the one dialog Save All opens, in place of a name prompt per un-named Part.

/// What Save All will do with a Part's file.
enum SaveAllStatus {
  /// No file yet (or a name that was assigned but never written): the file name is editable.
  newFile,

  /// Has its own file and unsaved edits: written in place.
  changed,

  /// Has its own file and nothing to write: listed, not written.
  unchanged,

  /// Has unsaved edits, but the file was modified on disk since this session read it: the user chooses Overwrite or Keep theirs.
  changedOnDisk,
}

/// One project Part as Save All sees it. [relativePath] is its file (the proposed name for a new Part).
class SaveAllPart {
  const SaveAllPart({
    required this.partId,
    required this.name,
    required this.relativePath,
    required this.status,
    this.sharesFileWith,
  });

  final String partId;
  final String name;
  final String relativePath;
  final SaveAllStatus status;

  /// Set when this Part and another were on one file and this one must be given another (never the root). It is a [newFile] row;
  /// the name is the session's only once its file is written ([SaveAllDialogResult.renamedPartIds]).
  final String? sharesFileWith;
}

/// What the user confirmed: the file for each Part to write, and the files they chose to keep as they are on disk.
class SaveAllDialogResult {
  const SaveAllDialogResult({
    required this.pathByPartId,
    required this.skippedChangedPaths,
    required this.renamedPartIds,
    this.overwritePaths = const {},
  });

  /// The file per Part id, for the rows to write: new, changed, and changed-on-disk set to Overwrite. Unchanged rows and Keep
  /// theirs rows are not in it.
  final Map<String, String> pathByPartId;

  /// The paths of changed-on-disk rows left on Keep theirs: not written.
  final Set<String> skippedChangedPaths;

  /// The paths of changed-on-disk rows set to Overwrite: the only changed files that may be replaced.
  final Set<String> overwritePaths;

  /// The Part ids (of [pathByPartId]) that came in as a shared-file clash and were given a name here.
  final Set<String> renamedPartIds;
}

/// "Save all in FOLDER": one row per project Part with its file name and status. [existingFiles] is the folder's listing, used
/// to say that a typed name replaces a file there ([listingFailed]: it could not be read, so the dialog says so). Returns null when cancelled.
/// [onSaveAllAsCopies], when given, adds a "Save all as copies…" button (W6, the way to another folder): the dialog closes as
/// cancelled and the callback runs.
Future<SaveAllDialogResult?> showSaveAllDialog(
  BuildContext context, {
  required String folderName,
  required List<SaveAllPart> parts,
  Iterable<String> existingFiles = const [],
  bool listingFailed = false,
  VoidCallback? onSaveAllAsCopies,
}) {
  return showDialog<SaveAllDialogResult>(
    context: context,
    barrierDismissible: false,
    builder: (context) => _SaveAllDialog(
      folderName: folderName,
      parts: parts,
      existingFiles: existingFiles.toList(),
      listingFailed: listingFailed,
      onSaveAllAsCopies: onSaveAllAsCopies,
    ),
  );
}

class _SaveAllDialog extends StatefulWidget {
  const _SaveAllDialog({
    required this.folderName,
    required this.parts,
    required this.existingFiles,
    required this.listingFailed,
    this.onSaveAllAsCopies,
  });

  final String folderName;
  final List<SaveAllPart> parts;
  final List<String> existingFiles;
  final bool listingFailed;
  final VoidCallback? onSaveAllAsCopies;

  @override
  State<_SaveAllDialog> createState() => _SaveAllDialogState();
}

class _SaveAllDialogState extends State<_SaveAllDialog> {
  late final Map<String, TextEditingController> _names = {
    for (final part in widget.parts)
      if (part.status == SaveAllStatus.newFile) part.partId: TextEditingController(text: stripNativeExtension(part.relativePath.split('/').last)),
  };

  /// Per changed-on-disk row: true is Overwrite. The default is Keep theirs.
  final Map<String, bool> _overwrite = {};

  @override
  void dispose() {
    for (final controller in _names.values) {
      controller.dispose();
    }
    super.dispose();
  }

  /// A new row keeps the folder part of its proposed path; only the file name is typed.
  String _folderOf(SaveAllPart part) {
    final slash = part.relativePath.lastIndexOf('/');
    return slash < 0 ? '' : part.relativePath.substring(0, slash + 1);
  }

  String _pathOf(SaveAllPart part) {
    final controller = _names[part.partId];
    if (controller == null) return part.relativePath;
    return withDefaultExtension('${_folderOf(part)}${controller.text.trim()}');
  }

  Map<String, String?> _errors() {
    final paths = {for (final part in widget.parts) part.partId: _pathOf(part)};
    return {for (final part in widget.parts) part.partId: _errorOf(part, paths)};
  }

  String? _errorOf(SaveAllPart part, Map<String, String> paths) {
    final controller = _names[part.partId];
    if (controller == null) return null;
    final invalid = validateProjectRelativePath(controller.text);
    if (invalid != null) return invalid;
    final path = paths[part.partId]!;
    for (final other in widget.parts) {
      if (other.partId == part.partId) continue;
      final taken = findNativeNameCollision(path, [paths[other.partId]!]);
      if (taken != null) return 'Another file in this save is already $taken';
    }
    return null;
  }

  bool _isWritten(SaveAllPart part) => switch (part.status) {
        SaveAllStatus.newFile || SaveAllStatus.changed => true,
        SaveAllStatus.unchanged => false,
        SaveAllStatus.changedOnDisk => _overwrite[part.partId] ?? false,
      };

  static String _label(SaveAllStatus status) => switch (status) {
        SaveAllStatus.newFile => 'new',
        SaveAllStatus.changed => 'changed',
        SaveAllStatus.unchanged => 'unchanged',
        SaveAllStatus.changedOnDisk => 'changed on disk',
      };

  void _confirm() {
    final paths = <String, String>{};
    final skipped = <String>{};
    final renamed = <String>{};
    final overwrite = <String>{};
    for (final part in widget.parts) {
      if (_isWritten(part)) {
        if (part.status == SaveAllStatus.changedOnDisk) overwrite.add(part.relativePath);
        paths[part.partId] = _pathOf(part);
        if (part.sharesFileWith != null) renamed.add(part.partId);
      } else if (part.status == SaveAllStatus.changedOnDisk) {
        skipped.add(part.relativePath);
      }
    }
    Navigator.of(context).pop(SaveAllDialogResult(pathByPartId: paths, skippedChangedPaths: skipped, renamedPartIds: renamed, overwritePaths: overwrite));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final errors = _errors();
    final anyError = errors.values.any((e) => e != null);
    final writeCount = widget.parts.where(_isWritten).length;
    final unchangedCount = widget.parts.where((part) => part.status == SaveAllStatus.unchanged).length;
    final keptCount = widget.parts.where((part) => part.status == SaveAllStatus.changedOnDisk && !_isWritten(part)).length;
    return AlertDialog(
      key: const ValueKey('save-all-dialog'),
      title: Text('Save all in ${widget.folderName}'),
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [for (final part in widget.parts) _row(context, part, errors[part.partId])],
              ),
            ),
            const SizedBox(height: 8),
            Text(
              [
                if (unchangedCount > 0) '$unchangedCount unchanged, not written',
                if (keptCount > 0) '$keptCount kept as on disk',
                if (widget.listingFailed) 'The folder could not be listed: a name already in use will be replaced',
              ].join('. '),
              key: const ValueKey('save-all-summary'),
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
      actions: [
        if (widget.onSaveAllAsCopies != null)
          TextButton(
            key: const ValueKey('save-all-as-copies'),
            onPressed: () {
              Navigator.of(context).pop();
              widget.onSaveAllAsCopies!();
            },
            child: const Text('Save all as copies…'),
          ),
        TextButton(key: const ValueKey('save-all-cancel'), onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey('save-all-save'),
          onPressed: anyError || writeCount == 0 ? null : _confirm,
          child: Text(writeCount == 1 ? 'Save 1 file' : 'Save $writeCount files'),
        ),
      ],
    );
  }

  Widget _row(BuildContext context, SaveAllPart part, String? error) {
    final theme = Theme.of(context);
    final id = part.partId;
    final controller = _names[id];
    final file = part.relativePath.split('/').last;
    return Padding(
      key: ValueKey('save-all-row-$id'),
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text(part.name, style: theme.textTheme.titleSmall, overflow: TextOverflow.ellipsis)),
              Text(
                _label(part.status),
                key: ValueKey('save-all-status-$id'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: part.status == SaveAllStatus.changedOnDisk ? Colors.orange : null,
                ),
              ),
            ],
          ),
          if (controller != null)
            TextField(
              key: ValueKey('save-all-file-$id'),
              controller: controller,
              decoration: InputDecoration(
                isDense: true,
                labelText: 'File name',
                suffixText: kNativeFileExtension,
                errorText: error,
                helperText: part.sharesFileWith == null
                    ? (widget.existingFiles.any((f) => findNativeNameCollision(_pathOf(part), [f]) != null)
                        ? 'A file of this name exists and will be replaced'
                        : null)
                    : 'Shares a file with ${part.sharesFileWith}: give it another name',
                helperStyle: const TextStyle(color: Colors.orange),
              ),
              onChanged: (_) => setState(() {}),
            )
          else
            Text(file, key: ValueKey('save-all-file-text-$id'), style: theme.textTheme.bodySmall),
          if (part.status == SaveAllStatus.changedOnDisk)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(
                spacing: 8,
                children: [
                  ChoiceChip(
                    key: ValueKey('save-all-keep-$id'),
                    label: const Text('Keep theirs'),
                    selected: !(_overwrite[id] ?? false),
                    onSelected: (_) => setState(() => _overwrite[id] = false),
                  ),
                  ChoiceChip(
                    key: ValueKey('save-all-overwrite-$id'),
                    label: const Text('Overwrite'),
                    selected: _overwrite[id] ?? false,
                    onSelected: (_) => setState(() => _overwrite[id] = true),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
