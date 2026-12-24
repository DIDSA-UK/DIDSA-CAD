/// An AI's answer, shown before anything comes of it: each change from what, to what, and why. New settings are tried in a slice first; the
/// numbers of a printer or a filament go into its form, where the user looks at them again.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../home/home_theme.dart' show pushHomeRoute;
import 'ai_about_print.dart' show kPlateShapes, kZeroPoints;
import 'ai_answer.dart';
import 'my_filament_form.dart';
import 'my_printer_form.dart';
import 'my_profiles.dart';
import 'setting_editors.dart';
import 'setting_table.dart';
import 'slice_runner.dart';
import 'slicer_api.dart';
import 'slicer_controller.dart';
import 'slicer_format.dart';
import 'slicer_pickers.dart' show kNotCheckable;
import 'slicer_widgets.dart';

/// [from] and [to] as they are shown.
class _ChangeLine extends StatelessWidget {
  const _ChangeLine({required this.name, required this.label, required this.from, required this.to, required this.why});

  final String name;
  final String label;
  final String from;
  final String to;

  /// The AI's own words: plain text, whatever is in it.
  final String why;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      key: ValueKey('change-$name'),
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: theme.textTheme.titleSmall),
          Text.rich(
            TextSpan(children: [TextSpan(text: '$from → ', style: TextStyle(color: theme.colorScheme.onSurfaceVariant)), TextSpan(text: to, style: const TextStyle(fontWeight: FontWeight.w700))]),
            semanticsLabel: 'from $from to $to',
          ),
          Text(why.isEmpty ? 'It gave no reason.' : 'The AI says: $why', style: theme.textTheme.bodySmall),
        ],
      ),
    );
  }
}

class _Frame extends StatelessWidget {
  const _Frame({required this.title, required this.children, required this.below});

  final String title;
  final List<Widget> children;
  final List<Widget> below;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(toolbarHeight: 48, title: Text(title)),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: SingleChildScrollView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 16), child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children))),
                  Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 8), child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: below)),
                ],
              ),
            ),
          ),
        ),
      );
}

String _withUnit(Object? value, String unit) => switch (value) {
      null => 'not known',
      final num n => '${formatNumber(n, decimals: 3)}${unit.isEmpty || unit == '%' || unit == '°' ? '' : ' '}$unit',
      final other => '$other',
    };

/// The numbers of a filament that prints as [own] does with [settings] on top, which is what was tried. Settings lean on each other where a
/// filament's numbers do not: the first layer's heat moves along with the rest, and of the two fan speeds the one not set gives way.
/// [usual] is the heat before, and [hottest] what the printer may have.
Map<String, double> tunedNumbers(Map<String, double> own, Map<String, double> settings, {required Map<String, double> usual, required Map<String, double> hottest}) {
  final all = {...own, ...settings};
  for (final name in const ['nozzle_c', 'bed_c']) {
    final to = settings[name], was = usual[name], start = own['first_layer_$name'];
    if (to == null || was == null || start == null) continue;
    final range = kMyFilamentRanges[name]!, high = math.min(range.high, hottest[name] ?? range.high);
    all['first_layer_$name'] = name == 'bed_c' && (to == 0 || (start == 0 && was != 0)) ? 0 : (was == 0 ? to : to + start - was).clamp(range.low, math.max(range.low, high)).toDouble();
  }
  if ((all['fan_percent'], all['fan_low_percent']) case (final fast?, final slow?) when slow > fast) {
    settings.containsKey('fan_percent') ? all['fan_low_percent'] = fast : all['fan_percent'] = slow;
  }
  return all;
}

/// Other settings for what is on the plate. True when they are in use.
class AiTuneScreen extends StatefulWidget {
  const AiTuneScreen({super.key, required this.slicer, required this.changes});

  final SlicerController slicer;

  /// Checked already, and none of them as it is now.
  final List<AiChange> changes;

  @override
  State<AiTuneScreen> createState() => _AiTuneScreenState();
}

class _AiTuneScreenState extends State<AiTuneScreen> {
  SlicerController get _slicer => widget.slicer;
  late final Map<String, Object> _values = {for (final change in widget.changes) change.name: change.to};

  /// As they were when this was opened: what is behind this screen does not change them.
  late final Map<String, String> _before = {for (final change in widget.changes) change.name: _text(change.name, _slicer.setting(change.name))};
  late final Map<String, String> _along = {
    for (final MapEntry(key: name, value: then) in _slicer.movedBy(_values).entries) name: '${aboutSetting(name)!.label}: ${_text(name, _slicer.setting(name))} → ${_text(name, then)}',
  };
  late final SliceResult? _was = _slicer.outOfDate ? null : _slicer.result;

  SliceRun? _run;
  SlicePhase _phase = SlicePhase.idle;
  SliceTrial? _trial;
  String? _problem;
  String? _keptAs;

  String _text(String name, Object? value) => switch (value) {
        final num n when name != SettingName.walls => _withUnit(n, aboutSetting(name)?.unit ?? ''),
        final num n => '${n.round()} (${valueText(_slicer, name, n)})',
        _ => valueText(_slicer, name, value),
      };

  @override
  void dispose() {
    if (_run case final run?) _slicer.stopTrial(run);
    if (_trial case final trial?) _slicer.dropTrial(trial);
    super.dispose();
  }

  Future<void> _try() async {
    final run = _run = SliceRun(onPhase: (phase) {
      if (mounted) setState(() => _phase = phase);
    });
    setState(() {
      _phase = SlicePhase.sending;
      _problem = null;
    });
    SliceTrial? trial;
    String? problem;
    try {
      trial = await _slicer.trySettings(run, _values);
    } on SliceStopped {
      return;
    } on SlicerApiException catch (e) {
      problem = e.message;
    }
    if (!mounted || run.stopped) {
      if (trial != null) _slicer.dropTrial(trial);
      return;
    }
    setState(() {
      _run = null;
      _phase = SlicePhase.idle;
      _trial = trial;
      _problem = problem;
    });
  }

  void _stop() {
    if (_run case final run?) _slicer.stopTrial(run);
    setState(() {
      _run = null;
      _phase = SlicePhase.idle;
    });
  }

  void _use() {
    final trial = _trial!;
    if (_slicer.useTrial(trial)) {
      _trial = null; // it is the plate's result now
      return Navigator.of(context).pop(true);
    }
    _slicer.dropTrial(trial);
    setState(() {
      _trial = null;
      _problem = 'Something on the plate has changed since. Try them again.';
    });
  }

  /// Those that a filament of the user's own can hold.
  Map<String, double> get _ofFilament => {for (final change in widget.changes) if (kMyFilamentRanges.containsKey(change.name) && change.to is num) change.name: (change.to as num).toDouble()};

  Future<void> _keepFilament() async {
    // What was tried is all of it: also what the user had set by hand before.
    final byHand = {for (final name in kMyFilamentRanges.keys) if (_slicer.isChanged(name)) if (_slicer.setting(name) case final num n) name: n.toDouble()};
    final now = _slicer.filament!, name = '${now.name}, tuned';
    final MyFilament start;
    try {
      start = MyFilament(
        id: newOwnId(),
        name: name.length > kLongestName ? 'My ${now.type}, tuned' : name,
        base: now.own?.base ?? now.id,
        baseName: now.own?.baseName ?? now.name,
        numbers: tunedNumbers(
          {...?now.own?.numbers},
          {...byHand, ..._ofFilament},
          usual: {for (final name in const ['nozzle_c', 'bed_c']) if (_slicer.defaultFor(name) case final num n) name: n.toDouble()},
          hottest: {'nozzle_c': _slicer.printer!.maxNozzleC, 'bed_c': _slicer.printer!.maxBedC},
        ),
      );
    } on FormatException catch (e) {
      return setState(() => _problem = "This can't be kept as a filament: ${e.message}");
    }
    final kept = await pushHomeRoute<MyProfile>(context, (_) => MyFilamentForm(slicer: _slicer, start: start, isNew: true, id: start.id));
    if (kept != null && mounted) setState(() => _keptAs = kept.name);
  }

  @override
  Widget build(BuildContext context) {
    final trial = _trial, busy = _run != null, theme = Theme.of(context);
    return ListenableBuilder(
      listenable: _slicer,
      builder: (context, _) {
        final result = trial?.result, was = _was;
        final warnings = _slicer.warningsWith(_values, supportsNeeded: _values[SettingName.supports] == 'on' ? null : result?.supportsNeeded);
        return _Frame(
          title: 'What the AI would change',
          below: [
            if (trial == null)
              busy
                  ? OutlinedButton(key: const ValueKey('ai-try-stop'), onPressed: _stop, child: Text(_slicer.onDevice ? 'Slicing. Stop' : switch (_phase) { SlicePhase.waiting => 'Waiting for the server. Stop', SlicePhase.slicing => 'Slicing. Stop', _ => 'Sending. Stop' }))
                  : FilledButton.icon(key: const ValueKey('ai-try'), onPressed: _slicer.canSlice ? _try : null, icon: const Icon(Icons.layers_outlined), label: const Text('Try them in a slice'))
            else
              FilledButton.icon(key: const ValueKey('ai-use'), onPressed: _use, icon: const Icon(Icons.check), label: const Text('Use these settings')),
          ],
          children: [
            const Text('Nothing has been changed yet. An AI can be wrong: use these only if they make sense to you.'),
            const SizedBox(height: 8),
            for (final change in widget.changes) _ChangeLine(name: change.name, label: aboutSetting(change.name)!.label, from: _before[change.name]!, to: _text(change.name, change.to), why: change.why),
            if (_along.isNotEmpty) Text(['These change along with them:', ..._along.values].join('\n'), key: const ValueKey('ai-along')),
            const SizedBox(height: 8),
            for (final warning in warnings.take(4)) SlicerMessage(key: ValueKey('ai-warning-${warning.id}'), level: warning.level, text: '${warning.text} ${warning.cost}'),
            if (_problem case final problem?) SlicerMessage(key: const ValueKey('ai-try-problem'), bad: true, text: problem),
            if (!_slicer.canSlice && !busy && trial == null) const Text("The plate can't be sliced just now, so they can't be tried. Go back and see what it needs."),
            if (result != null)
              Column(
                key: const ValueKey('ai-tried'),
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Sliced with them: ${formatPrintTime(result.seconds)}, ${formatGrams(result.grams)}', style: theme.textTheme.titleSmall),
                  if (was != null) Text('As it was: ${formatPrintTime(was.seconds)}, ${formatGrams(was.grams)}'),
                  Text('${result.fullyChecked ? 'The file passed our check.' : "$kNotCheckable."} Whether the print is better, only a print can tell.'),
                  if (_slicer.takesOwn && _ofFilament.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    _keptAs == null
                        ? OutlinedButton(key: const ValueKey('ai-keep-filament'), onPressed: _keepFilament, child: const Text('Also keep the filament\'s part as my own'))
                        : Text('$_keptAs is kept under My filaments.'),
                  ],
                ],
              ),
          ],
        );
      },
    );
  }
}

/// The numbers of a new printer or filament. Answers with it once it is kept: the form does that, and only the form.
class AiNewProfileScreen extends StatelessWidget {
  const AiNewProfileScreen({super.key, required this.slicer, required this.made, required this.usual, required this.changes});

  final SlicerController slicer;

  /// A printer is not confirmed: that is for the user, in the form.
  final MyProfile made;

  /// What its base has.
  final Map<String, Object?> usual;
  final List<AiChange> changes;

  (String, String) _about(String name) => switch (name) {
        'shape' => ('Shape of the plate', ''),
        'zero' => ('Where X0 Y0 is', ''),
        _ => switch (made is MyPrinter ? printerField(name) : filamentField(name)) { final about => (about.label, about.unit) },
      };

  String _text(String name, Object? value) {
    if (value is String) return [...kPlateShapes, ...kZeroPoints].where((word) => word.value == value).firstOrNull?.label ?? value;
    return _withUnit(value, _about(name).$2);
  }

  Future<void> _toForm(BuildContext context) async {
    final MyProfile? kept = await pushHomeRoute<MyProfile>(
      context,
      (_) => switch (made) {
        final MyPrinter start => MyPrinterForm(slicer: slicer, start: start, isNew: true, id: start.id),
        final MyFilament start => MyFilamentForm(slicer: slicer, start: start, isNew: true, id: start.id),
      },
    );
    if (kept != null && context.mounted) Navigator.of(context).pop(kept);
  }

  @override
  Widget build(BuildContext context) => _Frame(
        title: 'What the AI says',
        below: [FilledButton(key: const ValueKey('ai-to-form'), onPressed: () => _toForm(context), child: const Text('Check them in the form'))],
        children: [
          Text(made is MyPrinter
              ? 'Based on ${made.baseName}. Nothing is kept yet. An AI can be wrong about a printer: check the size and the highest temperatures against the printer or its manual, not against this.'
              : 'Based on ${made.baseName}. Nothing is kept yet. Compare the temperatures with the label on the spool.'),
          const SizedBox(height: 8),
          for (final change in changes) _ChangeLine(name: change.name, label: _about(change.name).$1, from: _text(change.name, usual[change.name]), to: _text(change.name, change.to), why: change.why),
        ],
      );
}
