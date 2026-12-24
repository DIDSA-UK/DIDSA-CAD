/// What to ask about a STEP, IGES or DIDSA file: which of its solids to print, and where the other files of an assembly are.
library;

import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'place_as.dart';
import 'slicer_api.dart';
import 'slicer_controller.dart' show SolidChoice;
import 'slicer_files.dart' show PickedModel;
import 'slicer_part.dart' show formatSize;

/// [canJoin]: whether the server can make one object of them.
Future<SolidChoice?> showSolidsDialog(BuildContext context, FileSolids found, {required bool canJoin}) =>
    showDialog<SolidChoice>(context: context, barrierDismissible: false, builder: (context) => _SolidsDialog(found, canJoin: canJoin));

class _SolidsDialog extends StatefulWidget {
  const _SolidsDialog(this.found, {required this.canJoin});

  final FileSolids found;
  final bool canJoin;

  @override
  State<_SolidsDialog> createState() => _SolidsDialogState();
}

class _SolidsDialogState extends State<_SolidsDialog> {
  late final List<FileSolid> _solids = widget.found.solids;

  /// All that are not hidden, to begin with.
  late final Set<int> _chosen = {for (final (i, solid) in _solids.indexed) if (!solid.hidden) i};
  PlaceAs _placeAs = PlaceAs.apart;

  @override
  Widget build(BuildContext context) {
    final small = TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant), missing = widget.found.missing;
    return AlertDialog(
      key: const ValueKey('solids-dialog'),
      scrollable: true,
      title: const Text('Which parts to print?'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (missing.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  'Not here, because their files were not found: ${missing.join(', ')}.',
                  key: const ValueKey('solids-missing'),
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            if (_solids.length > 1)
              Wrap(
                children: [
                  TextButton(
                    key: const ValueKey('solids-all'),
                    onPressed: _chosen.length < _solids.length ? () => setState(() => _chosen.addAll([for (var i = 0; i < _solids.length; i++) i])) : null,
                    child: const Text('All'),
                  ),
                  TextButton(key: const ValueKey('solids-none'), onPressed: _chosen.isEmpty ? null : () => setState(_chosen.clear), child: const Text('None')),
                ],
              ),
            for (final (i, solid) in _solids.indexed)
              CheckboxListTile(
                key: ValueKey('solid-$i'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _chosen.contains(i),
                onChanged: (_) => setState(() => _chosen.remove(i) || _chosen.add(i)),
                title: Text(solid.name.isEmpty ? 'Part ${i + 1}' : solid.name),
                subtitle: Text('${formatSize(vm.Vector3.array(solid.size))}${solid.hidden ? ', hidden in the design' : ''}'),
              ),
            if (_chosen.length > 1) PlaceAsChoice(value: _placeAs, onChanged: (way) => setState(() => _placeAs = way), canJoin: widget.canJoin),
            const SizedBox(height: 8),
            Text('These stay as they are in the file. A part sent from 3D modelling with Send to slicer can be updated when its design changes.', style: small),
          ],
        ),
      ),
      actions: [
        TextButton(key: const ValueKey('solids-cancel'), onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey('solids-ok'),
          onPressed: _chosen.isEmpty ? null : () => Navigator.of(context).pop((chosen: _chosen.toList()..sort(), placeAs: _chosen.length > 1 ? _placeAs : PlaceAs.apart)),
          child: Text(_chosen.length < 2 ? 'Add' : (_placeAs == PlaceAs.oneObject ? 'Add as one object' : 'Add ${_chosen.length} parts')),
        ),
      ],
    );
  }
}

/// The files the user chose, none to go on without, or null to leave it.
Future<List<PickedModel>?> showMissingFilesDialog(BuildContext context, List<String> missing, Future<List<PickedModel>?> Function() pick) => showDialog<List<PickedModel>>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        key: const ValueKey('missing-dialog'),
        title: const Text('This assembly needs other files'),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('These were not found beside it or in the project you used last, or there are several of that name:'),
            const SizedBox(height: 8),
            for (final name in missing.take(20)) Text(name),
            if (missing.length > 20) Text('and ${missing.length - 20} more'),
            const SizedBox(height: 8),
            const Text('Choose them, several at once if you can. Without them, their parts are left out.'),
          ],
        ),
        actions: [
          TextButton(key: const ValueKey('missing-cancel'), onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
          TextButton(key: const ValueKey('missing-without'), onPressed: () => Navigator.of(context).pop(const <PickedModel>[]), child: const Text('Go on without')),
          FilledButton(
            key: const ValueKey('missing-choose'),
            onPressed: () async {
              try {
                final more = await pick();
                if (more != null && context.mounted) Navigator.of(context).pop(more);
              } catch (error) {
                if (context.mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text("Couldn't open that: $error")));
              }
            },
            child: const Text('Choose files'),
          ),
        ],
      ),
    );
