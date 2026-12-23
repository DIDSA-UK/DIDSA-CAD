/// The print time slider: faster to the left, finer to the right, with a real time at every stop as soon as it has been sliced.
///
/// The track is coloured by the worst warning at each stop, with that warning's mark under it, so the risky end is seen before it is reached.
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'slicer_controller.dart';
import 'slicer_format.dart';
import 'slicer_pickers.dart';
import 'time_ladder.dart';
import 'warning_widgets.dart';

class TimeSlider extends StatefulWidget {
  const TimeSlider({super.key, required this.slicer});

  final SlicerController slicer;

  @override
  State<TimeSlider> createState() => _TimeSliderState();
}

class _TimeSliderState extends State<TimeSlider> {
  /// The time last asked for, and the stop it led to: what is said about it holds only there.
  ({double seconds, LadderStop stop})? _target;

  SlicerController get _slicer => widget.slicer;

  Future<void> _askTime() async {
    final now = _slicer.timeStops[_slicer.stopIndex].seconds;
    if (now == null) return;
    final wanted = await askPrintTime(context, seconds: now);
    if (wanted == null || !mounted || _slicer.chooseTime(wanted) == null) return;
    setState(() => _target = (seconds: wanted, stop: _slicer.timeStops[_slicer.stopIndex].stop));
  }

  Future<void> _askPriority() async {
    final word = await pickWord(
      context,
      title: 'What matters most',
      chosen: _slicer.priority.name,
      words: [for (final p in PrintPriority.values) (value: p.name, label: p.label, help: p.help)],
    );
    if (word != null) _slicer.choosePriority(PrintPriority.values.byName(word));
  }

  static String _time(TimeStop stop) => '${stop.real ? '' : 'about '}${formatPrintTime(stop.seconds!)}';

  @override
  Widget build(BuildContext context) {
    final stops = _slicer.timeStops;
    if (stops.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context), small = TextStyle(fontSize: 12, color: theme.colorScheme.onSurfaceVariant);
    // From the left: the fastest first.
    final shown = stops.reversed.toList(), at = stops.length - 1 - _slicer.stopIndex, now = shown[at];
    final known = now.seconds != null;
    return Column(
      key: const ValueKey('time-slider'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          children: [
            _Tappable(
              key: const ValueKey('target-time'),
              label: known ? 'Print time, ${_time(now)}. Type another' : 'Print time, not known yet',
              onTap: known ? _askTime : null,
              child: known
                  ? Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(child: Text(_time(now), key: const ValueKey('stop-time'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600))),
                        const SizedBox(width: 6),
                        Icon(Icons.edit_outlined, size: 16, color: theme.colorScheme.primary),
                      ],
                    )
                  : Text(
                      _slicer.parts.isEmpty
                          ? 'Print time'
                          : _slicer.timing
                              ? 'Working out the time…'
                              : 'Slice to see the time',
                      key: const ValueKey('stop-time'),
                      style: small.copyWith(fontSize: 14),
                    ),
            ),
            _Tappable(
              key: const ValueKey('matters'),
              label: 'What matters most, ${_slicer.priority.label}',
              onTap: _askPriority,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(child: Text.rich(TextSpan(text: 'What matters most: ', style: small, children: [TextSpan(text: _slicer.priority.label, style: TextStyle(fontWeight: FontWeight.w600, color: theme.colorScheme.onSurface))]))),
                  Icon(Icons.arrow_drop_down, size: 20, color: theme.colorScheme.primary),
                ],
              ),
            ),
          ],
        ),
        if (shown.length > 1) ...[
          _Track(stops: shown, at: at, onChanged: (i) => _slicer.chooseStop(shown[i].stop), say: (i) => _said(shown[i])),
          Row(
            children: [
              Expanded(child: Text(['Faster', if (shown.first.seconds != null) _time(shown.first)].join(' · '), key: const ValueKey('fast-end'), style: small)),
              const SizedBox(width: 8),
              Expanded(child: Text([_slicer.priority.slowEnd, if (shown.last.seconds != null) _time(shown.last)].join(' · '), key: const ValueKey('slow-end'), style: small, textAlign: TextAlign.end)),
            ],
          ),
        ] else
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Text(
              'There is nothing left for the slider to move: the settings are locked. Tap a padlock to hand one back.',
              key: const ValueKey('all-locked'),
              style: small,
            ),
          ),
        if (_outOfReach(stops) case final words?) Padding(padding: const EdgeInsets.only(top: 4), child: Text(words, key: const ValueKey('out-of-reach'), style: const TextStyle(fontSize: 13))),
        const SizedBox(height: 8),
      ],
    );
  }

  String _said(TimeStop stop) => [
        if (stop.seconds != null) _time(stop) else 'time not known yet',
        if (stop.stop.rung == 0) "the printer's own settings",
        if (stop.level case final level?) level.word,
      ].join(', ');

  String? _outOfReach(List<TimeStop> stops) {
    final target = _target;
    if (target == null || !identical(stops[_slicer.stopIndex].stop, target.stop)) return null;
    final asked = formatPrintTime(target.seconds);
    final locked = kLadderSettings.any(_slicer.isLocked) ? ' with these settings locked' : '';
    return switch (stopFor(target.seconds, [for (final s in stops) s.seconds])?.reach) {
      TargetReach.tooFast => '$asked is out of reach for this part$locked. The quickest is ${_time(stops.last)}.',
      TargetReach.tooSlow => 'The slider does not go up to $asked for this part$locked. The slowest is ${_time(stops.first)}.',
      _ => null,
    };
  }
}

class _Tappable extends StatelessWidget {
  const _Tappable({super.key, required this.label, required this.onTap, required this.child});

  final String label;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
        button: onTap != null,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: onTap,
          child: ConstrainedBox(constraints: const BoxConstraints(minHeight: 40), child: Align(alignment: Alignment.centerLeft, widthFactor: 1, heightFactor: 1, child: child)),
        ),
      );
}

/// The slider's own margin, so that the marks stand under its stops.
const double _inset = 16;

Color _goodColor(BuildContext context) => Theme.of(context).brightness == Brightness.dark ? const Color(0xFF7CC47F) : const Color(0xFF2E7D32);

class _Track extends StatelessWidget {
  const _Track({required this.stops, required this.at, required this.onChanged, required this.say});

  final List<TimeStop> stops;
  final int at;
  final ValueChanged<int> onChanged;
  final String Function(int) say;

  @override
  Widget build(BuildContext context) {
    final last = stops.length - 1;
    return Column(
      children: [
        SliderTheme(
          data: SliderThemeData(
            trackHeight: 6,
            trackShape: _ColouredTrack([for (final s in stops) s.level == null ? _goodColor(context) : warningColor(context, s.level!)]),
            thumbColor: Theme.of(context).colorScheme.onSurface,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 11),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
            tickMarkShape: SliderTickMarkShape.noTickMark,
            showValueIndicator: ShowValueIndicator.never,
          ),
          child: SizedBox(
            height: 40,
            child: Slider(
              key: const ValueKey('time-track'),
              max: last.toDouble(),
              divisions: last,
              value: at.toDouble(),
              onChanged: (value) => onChanged(value.round()),
              semanticFormatterCallback: (value) => say(value.round().clamp(0, last)),
            ),
          ),
        ),
        SizedBox(
          height: 14,
          child: ExcludeSemantics(
            child: LayoutBuilder(
              builder: (context, box) => Stack(
                clipBehavior: Clip.none,
                children: [
                  for (final (i, s) in stops.indexed)
                    if (s.level case final level?)
                      Positioned(
                        left: _inset + (box.maxWidth - 2 * _inset) * i / last - 7,
                        child: Icon(warningIcon(level), key: ValueKey('stop-mark-$i'), size: 14, color: warningColor(context, level)),
                      ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Each stop's colour, from half way to the one before it to half way to the next.
class _ColouredTrack extends SliderTrackShape {
  const _ColouredTrack(this.colors);

  final List<Color> colors;

  @override
  Rect getPreferredRect({required RenderBox parentBox, Offset offset = Offset.zero, required SliderThemeData sliderTheme, bool isEnabled = false, bool isDiscrete = false}) {
    final height = sliderTheme.trackHeight ?? 6;
    return Rect.fromLTWH(offset.dx + _inset, offset.dy + (parentBox.size.height - height) / 2, math.max(0, parentBox.size.width - 2 * _inset), height);
  }

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required TextDirection textDirection,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isDiscrete = false,
    bool isEnabled = false,
  }) {
    final track = getPreferredRect(parentBox: parentBox, offset: offset, sliderTheme: sliderTheme);
    final step = colors.length < 2 ? 0.0 : track.width / (colors.length - 1);
    final canvas = context.canvas
      ..save()
      ..clipRRect(RRect.fromRectAndRadius(track.inflate(3), Radius.circular(track.height)));
    for (final (i, color) in colors.indexed) {
      final left = i == 0 ? track.left - 3 : track.left + step * (i - 0.5), right = i == colors.length - 1 ? track.right + 3 : track.left + step * (i + 0.5);
      canvas
        ..drawRect(Rect.fromLTRB(left, track.top, right, track.bottom), Paint()..color = color)
        ..drawCircle(Offset(track.left + step * i, track.center.dy), 1.5, Paint()..color = const Color(0xCCFFFFFF));
    }
    canvas.restore();
  }
}

/// Asks for a print time. The answer in seconds, or null.
Future<double?> askPrintTime(BuildContext context, {required double seconds}) => showDialog<double>(context: context, builder: (context) => _TimeDialog(seconds: seconds));

class _TimeDialog extends StatefulWidget {
  const _TimeDialog({required this.seconds});

  final double seconds;

  @override
  State<_TimeDialog> createState() => _TimeDialogState();
}

class _TimeDialogState extends State<_TimeDialog> {
  late final int _was = math.max(1, (widget.seconds / 60).round());
  late final TextEditingController _hours = TextEditingController(text: '${_was ~/ 60}'), _minutes = TextEditingController(text: '${_was % 60}');

  @override
  void dispose() {
    _hours.dispose();
    _minutes.dispose();
    super.dispose();
  }

  /// "1.5" hours is a time too, and an empty box is nothing.
  double? get _seconds {
    double? read(TextEditingController field) => field.text.trim().isEmpty ? 0 : parseNumber(field.text);
    final hours = read(_hours), minutes = read(_minutes);
    if (hours == null || minutes == null || hours < 0 || minutes < 0) return null;
    final seconds = hours * 3600 + minutes * 60;
    return seconds > 0 && seconds < 1e8 ? seconds : null;
  }

  @override
  Widget build(BuildContext context) {
    final seconds = _seconds;
    void done() {
      if (seconds != null) Navigator.of(context).pop(seconds);
    }

    Widget field(String key, String label, TextEditingController text, {bool first = false}) => Expanded(
          child: TextField(
            key: ValueKey(key),
            controller: text,
            autofocus: first,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(labelText: label),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => done(),
          ),
        );
    return AlertDialog(
      title: const Text('How long may it take?'),
      scrollable: true,
      content: dialogBody(
        children: [
          const Text('The slider moves to the nearest time this part can be printed in.'),
          const SizedBox(height: 16),
          Row(children: [field('target-hours', 'Hours', _hours, first: true), const SizedBox(width: 12), field('target-minutes', 'Minutes', _minutes)]),
          if (seconds == null) Padding(padding: const EdgeInsets.only(top: 8), child: Text('Type a time.', style: TextStyle(color: Theme.of(context).colorScheme.error))),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(key: const ValueKey('target-ok'), onPressed: seconds == null ? null : done, child: const Text('OK')),
      ],
    );
  }
}
