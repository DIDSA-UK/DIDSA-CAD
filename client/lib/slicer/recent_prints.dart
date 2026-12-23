/// The plates kept on this device: open, rename and delete them, and see what they take.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../layout/adaptive_sheet.dart';
import 'parts_list.dart';
import 'saved_prints.dart';
import 'slicer_controller.dart';
import 'slicer_format.dart';
import 'slicer_widgets.dart';

/// It closes when a print was opened or a new one begun.
Future<void> showRecentPrints(BuildContext context, SlicerController slicer, {DateTime Function() now = DateTime.now}) => showAdaptiveSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
          child: RecentPrints(slicer: slicer, now: now),
        ),
      ),
    );

class RecentPrints extends StatefulWidget {
  const RecentPrints({super.key, required this.slicer, this.now = DateTime.now});

  final SlicerController slicer;
  final DateTime Function() now;

  @override
  State<RecentPrints> createState() => _RecentPrintsState();
}

class _RecentPrintsState extends State<RecentPrints> {
  SavedPrints? _found;
  String? _problem;

  SlicerController get _slicer => widget.slicer;

  @override
  void initState() {
    super.initState();
    unawaited(_do(() async {}));
  }

  /// Does it, and reads the list again.
  Future<void> _do(Future<void> Function() work) async {
    SavedPrints? found;
    String? problem;
    try {
      await work();
      found = await _slicer.recentPrints();
    } catch (error) {
      problem = "Couldn't get at the prints kept on this device: $error";
    }
    if (!mounted) return;
    setState(() {
      _found = found ?? _found;
      _problem = problem;
    });
  }

  Future<void> _open(SavedPrint print) async {
    final navigator = Navigator.of(context), route = ModalRoute.of(context);
    if (await _slicer.openPrint(print.id)) {
      if (mounted && (route?.isCurrent ?? false)) navigator.pop();
    } else {
      await _do(() async {});
    }
  }

  Future<void> _rename(SavedPrint print) async {
    final name = await askName(context, print.label);
    if (name != null) await _do(() => _slicer.renamePrint(print.id, name));
  }

  Future<void> _delete(String title, String text, Future<void> Function() work) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          FilledButton(key: const ValueKey('print-delete-ok'), onPressed: () => Navigator.of(context).pop(true), child: const Text('Delete')),
        ],
      ),
    );
    if (sure ?? false) await _do(work);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: _slicer, builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    final theme = Theme.of(context), small = TextStyle(fontSize: 12, color: theme.colorScheme.onSurfaceVariant);
    final found = _found, prints = found?.prints ?? const <SavedPrint>[];
    final others = prints.where((p) => !_slicer.holdsPrint(p.id)).length + (found?.unreadable ?? 0);
    final used = prints.fold(found?.unreadableBytes ?? 0, (sum, p) => sum + p.bytes);
    return ListView(
      key: const ValueKey('recent-prints'),
      shrinkWrap: true,
      padding: const EdgeInsets.all(12),
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('Recent prints', style: theme.textTheme.titleMedium),
            TextButton.icon(
              key: const ValueKey('new-print'),
              onPressed: _slicer.hasParts && _slicer.canChangePrint
                  ? () {
                      Navigator.of(context).pop();
                      unawaited(_slicer.newPrint());
                    }
                  : null,
              icon: const Icon(Icons.add, size: 18),
              label: const Text('New print'),
            ),
          ],
        ),
        if (_problem case final problem?) SlicerMessage(key: const ValueKey('prints-problem'), bad: true, text: problem),
        if (_slicer.keepProblem case final problem?) SlicerMessage(bad: true, text: problem, actions: [('OK', _slicer.dropKeepProblem)]),
        if (_slicer.openProblem case final problem?) SlicerMessage(bad: true, text: problem, actions: [('OK', _slicer.dropOpenProblem)]),
        if (found == null && _problem == null) const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator())),
        if (found != null && prints.isEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Text('Nothing yet. A plate is kept here by itself.', style: small)),
        for (final print in prints) _line(context, print, small),
        if (found != null) ...[
          const SizedBox(height: 8),
          if (found.unreadable > 0)
            Text(
              "${found.unreadable} more can't be read by this version of the app (${formatBytes(found.unreadableBytes)}).",
              key: const ValueKey('prints-unreadable'),
              style: small,
            ),
          Text(
            'They take ${formatBytes(used)} on this device. The oldest are deleted by themselves beyond $kMostPrints prints or ${formatBytes(kMostPrintBytes)}.',
            key: const ValueKey('prints-space'),
            style: small,
          ),
          if (others > 0)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: const ValueKey('prints-delete-all'),
                onPressed: () => _delete(
                  'Delete the saved prints?',
                  '${others == 1 ? 'One saved print goes' : '$others saved prints go'}, with the models in ${others == 1 ? 'it' : 'them'}. The one that is open stays.',
                  () => _slicer.deleteOtherPrints(),
                ),
                child: const Text('Delete all but the open one'),
              ),
            ),
        ],
      ],
    );
  }

  Widget _line(BuildContext context, SavedPrint print, TextStyle small) {
    final open = print.id == _slicer.printId, scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: SlicerCard(
        key: ValueKey('print-${print.id}'),
        padding: const EdgeInsets.only(left: 10, top: 5, bottom: 5),
        border: open ? scheme.primary : null,
        onTap: open || !_slicer.canChangePrint ? null : () => _open(print),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(print.label, maxLines: 2, overflow: TextOverflow.ellipsis),
                  Text(
                    [
                      if (open) 'Open now',
                      print.parts == 1 ? '1 part' : '${print.parts} parts',
                      printerDisplayName(print.setup.printer.name),
                      formatDay(print.changed, widget.now()),
                      formatBytes(print.bytes),
                    ].join(' · '),
                    style: small,
                  ),
                ],
              ),
            ),
            PopupMenuButton<VoidCallback>(
              key: ValueKey('print-menu-${print.id}'),
              tooltip: 'More for ${print.label}',
              onSelected: (action) => action(),
              itemBuilder: (_) => [
                PopupMenuItem(key: const ValueKey('print-rename'), value: () => _rename(print), child: const Text('Rename')),
                if (!_slicer.holdsPrint(print.id))
                  PopupMenuItem(
                    key: const ValueKey('print-delete'),
                    value: () => _delete('Delete ${print.label}?', 'The plate and the models in it go from this device.', () => _slicer.deletePrint(print.id)),
                    child: const Text('Delete'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
