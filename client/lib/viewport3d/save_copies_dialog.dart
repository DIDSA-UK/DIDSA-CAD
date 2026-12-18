import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../assembly/relative_path.dart';
import '../assembly/save_copies.dart';
import '../storage/native_file_listing.dart';
import '../storage/project_root.dart';
import '../storage/storage_service.dart';

/// Bug report 2026-12-18 (W6): the dialog of File > "Save all as copies…" (the start of a Pack and Go), and the choice of what
/// happens after a copy that Save As of the root shares with it.

/// One project Part as the copy dialog lists it. [originalPath] is its file in the current project (null: no file yet).
class SaveCopiesPart {
  const SaveCopiesPart({required this.partId, required this.name, required this.originalPath});

  final String partId;
  final String name;
  final String? originalPath;
}

/// What the user confirmed: the folder, the new file for every Part, and whether to carry on in the copy.
class SaveCopiesResult {
  const SaveCopiesResult({required this.destination, required this.newPathByPartId, required this.openCopy});

  final ProjectRoot destination;

  /// The copy's file per Part id (every listed Part).
  final Map<String, String> newPathByPartId;

  /// True: open the copy's root. False (the default): keep working on the original.
  final bool openCopy;
}

/// "After copying": Open the copy / Keep working on the original. Shared by the copy dialog and Save As of the root.
class AfterCopyChoice extends StatelessWidget {
  const AfterCopyChoice({super.key, required this.openCopy, required this.onChanged});

  final bool openCopy;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('After copying', style: Theme.of(context).textTheme.labelMedium),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          children: [
            ChoiceChip(
              key: const ValueKey('after-copy-open'),
              label: const Text('Open the copy'),
              selected: openCopy,
              onSelected: (_) => onChanged(true),
            ),
            ChoiceChip(
              key: const ValueKey('after-copy-keep'),
              label: const Text('Keep working on the original'),
              selected: !openCopy,
              onSelected: (_) => onChanged(false),
            ),
          ],
        ),
      ],
    );
  }
}

/// [initialRoot] is the project's folder (null: the session has none yet, or it is a server project, and a folder must be chosen).
/// Returns null when cancelled.
Future<SaveCopiesResult?> showSaveCopiesDialog(
  BuildContext context, {
  required StorageService storageService,
  required ProjectRoot? initialRoot,
  required List<SaveCopiesPart> parts,
}) {
  return showDialog<SaveCopiesResult>(
    context: context,
    barrierDismissible: false,
    builder: (context) => _SaveCopiesDialog(storageService: storageService, initialRoot: initialRoot, parts: parts),
  );
}

class _SaveCopiesDialog extends StatefulWidget {
  const _SaveCopiesDialog({required this.storageService, required this.initialRoot, required this.parts});

  final StorageService storageService;
  final ProjectRoot? initialRoot;
  final List<SaveCopiesPart> parts;

  @override
  State<_SaveCopiesDialog> createState() => _SaveCopiesDialogState();
}

class _SaveCopiesDialogState extends State<_SaveCopiesDialog> {
  final _prefix = TextEditingController();
  final _suffix = TextEditingController();
  late final Map<String, TextEditingController> _names = {
    for (final part in widget.parts) part.partId: TextEditingController(text: _defaultName(part)),
  };

  /// The rows whose name was typed: they stop following the prefix and suffix.
  final Set<String> _edited = {};

  ProjectRoot? _destination;
  List<String> _existing = const [];
  bool _listingFailed = false;
  int _listingToken = 0;
  bool _openCopy = false;

  @override
  void initState() {
    super.initState();
    _destination = widget.initialRoot;
    unawaited(_loadListing());
  }

  @override
  void dispose() {
    _prefix.dispose();
    _suffix.dispose();
    for (final controller in _names.values) {
      controller.dispose();
    }
    super.dispose();
  }

  String _folderOf(SaveCopiesPart part) {
    final path = part.originalPath;
    final slash = path == null ? -1 : path.lastIndexOf('/');
    return slash < 0 ? '' : path!.substring(0, slash + 1);
  }

  /// The base name a row gets from the prefix and suffix as they are now (no folder, no extension).
  String _defaultName(SaveCopiesPart part) {
    final path = copyRelativePath(part.originalPath, prefix: _prefix.text, suffix: _suffix.text, fallbackName: part.name);
    return stripNativeExtension(path.split('/').last);
  }

  String _pathOf(SaveCopiesPart part) => withDefaultExtension('${_folderOf(part)}${_names[part.partId]!.text.trim()}');

  bool get _sameFolder => _destination != null && widget.initialRoot != null && _destination!.persistedKey == widget.initialRoot!.persistedKey;

  Future<void> _loadListing() async {
    final destination = _destination;
    final token = ++_listingToken;
    if (destination == null) return;
    var listing = <String>[];
    var failed = false;
    try {
      listing = await widget.storageService.listNativeFiles(destination);
    } on StorageException {
      failed = true;
    }
    if (!mounted || token != _listingToken) return;
    setState(() {
      _existing = listing;
      _listingFailed = failed;
    });
  }

  Future<void> _changeFolder() async {
    try {
      final picked = await widget.storageService.pickOrCreateProjectRoot();
      if (!mounted) return;
      if (picked is ServerProjectRoot) return; // Copies are written to a local folder.
      setState(() {
        _destination = picked;
        _existing = const [];
        _listingFailed = false;
      });
      unawaited(_loadListing());
    } on StorageException {
      // Cancelled: the folder stays as it was.
    }
  }

  void _affixChanged() {
    setState(() {
      for (final part in widget.parts) {
        if (!_edited.contains(part.partId)) _names[part.partId]!.text = _defaultName(part);
      }
    });
  }

  /// The original files of the project, as keys: a copy into the same folder may not take any of them.
  Set<String> get _originalKeys => {
        for (final part in widget.parts)
          if (part.originalPath != null) nativeBaseNameKey(part.originalPath!),
      };

  String? _errorOf(SaveCopiesPart part) {
    final invalid = validateProjectRelativePath(_names[part.partId]!.text);
    if (invalid != null) return invalid;
    final path = _pathOf(part);
    for (final other in widget.parts) {
      if (other.partId == part.partId) continue;
      if (findNativeNameCollision(path, [_pathOf(other)]) != null) return 'Another copy in this save is already ${_pathOf(other)}';
    }
    if (_sameFolder && _originalKeys.contains(nativeBaseNameKey(path))) {
      return 'This is an original file: a copy cannot replace it';
    }
    return null;
  }

  bool _replacesExisting(SaveCopiesPart part) => findNativeNameCollision(_pathOf(part), _existing) != null;

  void _confirm() {
    Navigator.of(context).pop(
      SaveCopiesResult(
        destination: _destination!,
        newPathByPartId: {for (final part in widget.parts) part.partId: _pathOf(part)},
        openCopy: _openCopy,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final errors = {for (final part in widget.parts) part.partId: _errorOf(part)};
    final canCopy = _destination != null && widget.parts.isNotEmpty && errors.values.every((e) => e == null);
    return AlertDialog(
      key: const ValueKey('save-copies-dialog'),
      title: const Text('Save all as copies'),
      content: SizedBox(
        width: 560,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    _destination == null ? 'Choose a folder for the copies' : 'Folder: ${_destination!.displayName}',
                    key: const ValueKey('save-copies-folder'),
                    style: theme.textTheme.bodyMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton(key: const ValueKey('save-copies-change-folder'), onPressed: _changeFolder, child: const Text('Change Folder')),
              ],
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('save-copies-prefix'),
                    controller: _prefix,
                    decoration: const InputDecoration(isDense: true, labelText: 'File name prefix'),
                    onChanged: (_) => _affixChanged(),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    key: const ValueKey('save-copies-suffix'),
                    controller: _suffix,
                    decoration: const InputDecoration(isDense: true, labelText: 'File name suffix'),
                    onChanged: (_) => _affixChanged(),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [for (final part in widget.parts) _row(context, part, errors[part.partId])],
              ),
            ),
            const SizedBox(height: 8),
            if (_listingFailed)
              Text('The folder could not be listed: a name already in use will be replaced', style: theme.textTheme.bodySmall),
            AfterCopyChoice(openCopy: _openCopy, onChanged: (value) => setState(() => _openCopy = value)),
          ],
        ),
      ),
      actions: [
        TextButton(key: const ValueKey('save-copies-cancel'), onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey('save-copies-confirm'),
          onPressed: canCopy ? _confirm : null,
          child: Text(widget.parts.length == 1 ? 'Copy 1 file' : 'Copy ${widget.parts.length} files'),
        ),
      ],
    );
  }

  Widget _row(BuildContext context, SaveCopiesPart part, String? error) {
    final theme = Theme.of(context);
    final id = part.partId;
    return Padding(
      key: ValueKey('save-copies-row-$id'),
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(part.name, style: theme.textTheme.titleSmall, overflow: TextOverflow.ellipsis),
          Text(
            part.originalPath == null ? 'No file yet' : 'Original: ${part.originalPath}',
            key: ValueKey('save-copies-original-$id'),
            style: theme.textTheme.bodySmall,
          ),
          TextField(
            key: ValueKey('save-copies-file-$id'),
            controller: _names[id],
            decoration: InputDecoration(
              isDense: true,
              labelText: 'New file name',
              suffixText: kNativeFileExtension,
              errorText: error,
              helperText: error == null && _replacesExisting(part) ? 'A file of this name exists and will be replaced' : null,
              helperStyle: const TextStyle(color: Colors.orange),
            ),
            onChanged: (_) => setState(() => _edited.add(id)),
          ),
        ],
      ),
    );
  }
}
