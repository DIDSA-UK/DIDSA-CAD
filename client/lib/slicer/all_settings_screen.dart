/// Every setting there is, in groups and searchable. What is not as the printer has it is marked, with a way back beside it.
library;

import 'package:material_ui/material_ui.dart';

import '../layout/layout_mode.dart';
import 'setting_editors.dart';
import 'setting_table.dart';
import 'slicer_controller.dart';

class AllSettingsScreen extends StatefulWidget {
  const AllSettingsScreen({super.key, required this.slicer});

  final SlicerController slicer;

  @override
  State<AllSettingsScreen> createState() => _AllSettingsScreenState();
}

class _AllSettingsScreenState extends State<AllSettingsScreen> {
  String _query = '';
  bool _onlyChanged = false;

  SlicerController get _slicer => widget.slicer;

  /// Locked at its usual value counts too: the time slider does not move it any more.
  bool _touched(SettingAbout about) => _slicer.isChanged(about.name) || _slicer.isLocked(about.name);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _slicer,
        builder: (context, _) {
          final all = _slicer.allSettings, changed = [for (final about in all) if (_touched(about)) about];
          final found = search(_onlyChanged ? changed : all, _query, (about) => '${about.label} ${about.group.label} ${about.also} ${about.help}');
          return Scaffold(
            appBar: AppBar(toolbarHeight: 48, title: const Text('All settings')),
            body: SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                        child: TextField(
                          key: const ValueKey('settings-search'),
                          autofocus: LayoutModeScope.isDesktop(context),
                          decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Find a setting', isDense: true),
                          onChanged: (query) => setState(() => _query = query),
                        ),
                      ),
                      if (changed.isNotEmpty || _onlyChanged)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: FilterChip(
                              key: const ValueKey('only-changed'),
                              label: Text('Only the ${changed.length} changed'),
                              selected: _onlyChanged,
                              onSelected: (on) => setState(() => _onlyChanged = on),
                            ),
                          ),
                        ),
                      Expanded(
                        child: found.isEmpty
                            ? Center(child: Text(_query.trim().isEmpty ? 'Everything is as the printer has it.' : 'Nothing matches. Try fewer words.'))
                            : ListView(
                                children: [
                                  for (final group in SettingGroup.values)
                                    if ([for (final about in found) if (about.group == group) about] case final here when here.isNotEmpty) ...[
                                      Padding(
                                        padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                                        child: Semantics(header: true, child: Text(group.label, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: Theme.of(context).colorScheme.primary))),
                                      ),
                                      for (final about in here) _line(context, about),
                                    ],
                                  const SizedBox(height: 16),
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

  Widget _line(BuildContext context, SettingAbout about) {
    final scheme = Theme.of(context).colorScheme, changed = _slicer.isChanged(about.name), locked = _slicer.isLocked(about.name);
    final wrong = _slicer.sliceProblem?.field == about.name ? _slicer.sliceProblem!.message : null;
    return ListTile(
      key: ValueKey('all-${about.name}'),
      title: Row(
        children: [
          Flexible(child: Text(about.label)),
          if (changed) Padding(padding: const EdgeInsets.only(left: 6), child: Icon(Icons.circle, size: 7, color: scheme.primary, semanticLabel: 'changed')),
        ],
      ),
      subtitle: Text(wrong ?? about.help, style: wrong == null ? null : TextStyle(color: scheme.error)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.3),
            child: Text(settingText(_slicer, about.name), textAlign: TextAlign.end, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, fontWeight: changed ? FontWeight.w700 : null)),
          ),
          if (changed)
            IconButton(
              key: ValueKey('back-${about.name}'),
              tooltip: 'Back to ${valueText(_slicer, about.name, _slicer.defaultFor(about.name))}',
              onPressed: () => _slicer.resetSetting(about.name),
              icon: const Icon(Icons.undo, size: 20),
            )
          else if (locked)
            IconButton(key: ValueKey('free-${about.name}'), tooltip: 'Hand back to the time slider', onPressed: () => _slicer.unlock(about.name), icon: const Icon(Icons.lock, size: 18)),
        ],
      ),
      onTap: () => editSetting(context, _slicer, about.name),
    );
  }
}
