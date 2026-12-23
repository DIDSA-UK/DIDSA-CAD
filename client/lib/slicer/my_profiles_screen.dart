/// The user's own printers, or filaments: choose one, make or change one, give one to somebody as a small file, or take one in.
///
/// Whatever comes out of a file is only ever put into the form: it is kept when the user has looked at it there, and the server has taken it.
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../home/home_theme.dart' show pushHomeRoute;
import 'ai_answer.dart' show AiJob;
import 'ai_ask_screen.dart';
import 'my_filament_form.dart';
import 'my_printer_form.dart';
import 'my_profiles.dart';
import 'slicer_controller.dart';
import 'slicer_files.dart';
import 'slicer_format.dart';

/// Answers with the one to use, or null.
class MyProfilesScreen extends StatefulWidget {
  const MyProfilesScreen({super.key, required this.slicer, required this.printers, this.saveFile, this.pickText, this.ai = const AiDoors()});

  final SlicerController slicer;

  /// Otherwise the filaments.
  final bool printers;

  /// Overridable for tests: the system's file dialogs.
  final Future<SaveOutcome> Function(File file, String name)? saveFile;
  final Future<String?> Function()? pickText;
  final AiDoors ai;

  @override
  State<MyProfilesScreen> createState() => _MyProfilesScreenState();
}

class _MyProfilesScreenState extends State<MyProfilesScreen> {
  SlicerController get _slicer => widget.slicer;
  String get _what => widget.printers ? 'printer' : 'filament';

  void _say(String text) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// The form for [one], or for a new one. It keeps what it is given only when the server takes it.
  Future<void> _edit(MyProfile? one, {bool isNew = false}) async {
    ScaffoldMessenger.of(context).removeCurrentSnackBar(); // it would lie over the form's Save
    final MyProfile? kept = await pushHomeRoute<MyProfile>(
      context,
      (_) => (one == null ? widget.printers : one is MyPrinter)
          ? MyPrinterForm(slicer: _slicer, start: one as MyPrinter?, isNew: isNew || one == null, id: one?.id ?? newOwnId())
          : MyFilamentForm(slicer: _slicer, start: one as MyFilament?, isNew: isNew || one == null, id: one?.id ?? newOwnId()),
    );
    if (kept != null) _say('${kept.name} is kept on this device. Tap it to use it.');
  }

  Future<void> _askAi() async {
    ScaffoldMessenger.of(context).removeCurrentSnackBar();
    final kept = await askAi(context, _slicer, widget.printers ? AiJob.printer : AiJob.filament, doors: widget.ai);
    if (kept is MyProfile) _say('${kept.name} is kept on this device. Tap it to use it.');
  }

  Future<void> _import() async {
    try {
      final text = await (widget.pickText ?? () => pickSmallText(most: kMostProfileBytes))();
      if (text == null) return;
      final one = readProfileFile(text, id: newOwnId());
      final known = switch (one) {
        MyPrinter() => _slicer.printers.any((p) => p.id == one.base),
        MyFilament() => _slicer.filaments.any((f) => f.own == null && f.id == one.base),
      };
      if (!known) {
        throw FormatException(one is MyPrinter
            ? "It is based on a printer that this server doesn't have."
            : "It is based on a filament that isn't for the printer you have chosen. Choose a printer it is for, then take it in again.");
      }
      if (mounted) await _edit(one, isNew: true);
    } on FormatException catch (e) {
      await _refuse(e.message);
    } on FileSystemException catch (e) {
      await _refuse("This device couldn't read the file: ${e.osError?.message ?? e.message}.");
    }
  }

  Future<void> _refuse(String why) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        key: const ValueKey('import-refused'),
        title: const Text("This file can't be used"),
        scrollable: true,
        content: Text(why),
        actions: [FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('OK'))],
      ),
    );
  }

  Future<void> _export(MyProfile one, {bool share = false}) async {
    final plain = one.name.replaceAll(RegExp(r'[^A-Za-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
    final name = '${plain.isEmpty ? 'my' : plain}.didsa-${one is MyPrinter ? 'printer' : 'filament'}.json';
    try {
      final outcome = await giveFile(
        await _slicer.temporaryFolder(),
        name,
        (file) => file.writeAsString(one.toFile()),
        widget.saveFile ?? (share ? sharePrintFile : (file, name) => savePrintFile(file, name, title: 'Save the $_what')),
      );
      if (outcome == SaveOutcome.saved) _say('Saved as $name.');
    } catch (error) {
      _say("Couldn't save the file: $error");
    }
  }

  Future<void> _delete(MyProfile one) async {
    if (_slicer.usesMine(one)) return _say('${one.name} is chosen just now. Choose another first.');
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${one.name}?'),
        content: const Text('Saved prints that were made with it keep a copy of their own.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          FilledButton(key: const ValueKey('delete-mine'), onPressed: () => Navigator.of(context).pop(true), child: const Text('Delete')),
        ],
      ),
    );
    if (sure == true) await _slicer.dropMine(one);
  }

  String _about(MyProfile one) => switch (one) {
        MyPrinter(:final numbers, :final round) => [
            round ? '${formatNumber(numbers['width_mm']!)} mm across' : '${formatNumber(numbers['width_mm']!)} × ${formatNumber(numbers['depth_mm']!)}',
            '${formatNumber(numbers['height_mm']!)} mm high',
            '${formatNumber(one.nozzleMm)} mm nozzle',
          ].join(' · '),
        MyFilament(:final numbers) => [
            if (numbers['nozzle_c'] case final c?) 'nozzle ${formatNumber(c)} °C',
            if (numbers['bed_c'] case final c?) 'plate ${formatNumber(c)} °C',
          ].join(' · '),
      };

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _slicer,
        builder: (context, _) {
          final all = <MyProfile>[...(widget.printers ? _slicer.myPrinters : _slicer.myFilaments)], can = _slicer.takesOwn;
          bool usable(MyProfile one) => can && (one is MyPrinter || _slicer.filaments.any((f) => f.id == one.id));
          return Scaffold(
            appBar: AppBar(toolbarHeight: 48, title: Text(widget.printers ? 'My printers' : 'My filaments')),
            body: SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: ListView(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                        child: Text(widget.printers
                            ? "If yours isn't in the list, start from the one most like it and change its size and limits. They are kept on this device, and we have tested none of them."
                            : 'Start from the filament most like yours and change what is different. They are kept on this device.'),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Wrap(
                          spacing: 12,
                          runSpacing: 8,
                          children: [
                            FilledButton.icon(key: const ValueKey('add-mine'), onPressed: can ? () => _edit(null) : null, icon: const Icon(Icons.add), label: Text('Add a $_what')),
                            OutlinedButton.icon(key: const ValueKey('import-mine'), onPressed: can ? _import : null, icon: const Icon(Icons.file_open_outlined), label: const Text('From a file')),
                            OutlinedButton.icon(key: const ValueKey('ai-mine'), onPressed: can ? _askAi : null, icon: const Icon(Icons.auto_awesome_outlined), label: const Text('Ask an AI')),
                          ],
                        ),
                      ),
                      if (!can) const Padding(padding: EdgeInsets.fromLTRB(16, 12, 16, 0), child: Text('This needs a server that is connected and up to date.')),
                      const SizedBox(height: 8),
                      for (final one in all)
                        ListTile(
                          key: ValueKey('mine-${one.id}'),
                          title: Text(one.name),
                          subtitle: Text([
                            if (_about(one) case final about when about.isNotEmpty) about,
                            if (one.baseName.isNotEmpty) 'Based on ${one.baseName}',
                            if (can && !usable(one)) 'For another printer than the one chosen',
                          ].join('\n')),
                          selected: _slicer.usesMine(one),
                          onTap: usable(one) ? () => Navigator.of(context).pop(one) : null,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(key: ValueKey('change-${one.id}'), tooltip: 'Change', onPressed: usable(one) ? () => _edit(one) : null, icon: const Icon(Icons.edit_outlined)),
                              PopupMenuButton<void Function()>(
                                key: ValueKey('more-${one.id}'),
                                tooltip: 'More',
                                onSelected: (act) => act(),
                                itemBuilder: (_) => [
                                  PopupMenuItem(value: () => _export(one), child: const Text('Save to a file')),
                                  if (canSharePrintFiles && widget.saveFile == null) PopupMenuItem(value: () => _export(one, share: true), child: const Text('Send to somebody')),
                                  PopupMenuItem(value: () => _delete(one), child: const Text('Delete')),
                                ],
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      );
}
