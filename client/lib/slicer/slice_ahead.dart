/// Slices the time slider's stops before anybody asks, one at a time, and keeps every finished slice of what is on the plate.
///
/// It knows nothing of ladders: it is told what is wanted, in order, whenever that changes. Its jobs give way to everybody else's on the
/// server, so it is only for a server that has [kBackgroundFeature]. The finished slices are kept with any server.
library;

import 'dart:async';
import 'dart:math' as math;

import 'slice_runner.dart';
import 'slicer_api.dart';
import 'slicer_part.dart';

/// One thing to slice. [what] is everything the file depends on. [ground] is all of that but what the slider moves.
class SliceOf {
  const SliceOf({
    required this.what,
    required this.ground,
    required this.printer,
    required this.filament,
    required this.quality,
    required this.settings,
    required this.items,
  });

  final String what;
  final String ground;
  final Object printer;
  final Object filament;
  final String quality;
  final Map<String, Object> settings;
  final List<({PlatePart part, List<double> rows})> items;
}

/// A finished slice, whose file is still on the server. [big] is what was known of [SliceAhead.big] with it.
typedef DoneSlice = ({String ground, SliceResult result, String jobId, bool? big});

/// A slice on its way.
typedef SliceUnderWay = ({SliceRun run, Future<SliceResult> result});

/// Problems with one stop's settings. Any other would meet the rest of them too.
const Set<String> _onlyThisStop = {'slicer_failed', 'empty_layer', 'timed_out', 'unsafe_gcode', 'off_plate', 'out_of_range'};

/// Problems that may be over in a while.
const Set<String> _passing = {'queue_full', kNoAnswer};

class SliceAhead {
  SliceAhead(this._runner, {required this.onChange, required this.pause, required this.bigFrom});

  final SliceRunner _runner;

  /// A slice was finished, or could not be. Whoever listens says what is wanted now.
  final void Function() onChange;

  /// How long nothing may change before anything is sent: the slider passes many stops, and a part many places.
  final Duration pause;

  /// The first slice of what is on the plate took longer than this: only the stop chosen is then sliced ahead.
  final Duration bigFrom;

  /// More finished slices than this are not kept: their files fill the server's disk.
  static const int _most = 40;
  static const int _mostTries = 6;

  final Map<String, DoneSlice> _done = {};
  final Set<String> _failed = {};
  String? _ground;
  bool? _big;

  List<SliceOf> _wanted = const [];
  SliceOf? _now;
  SliceUnderWay? _underWay;
  Timer? _soon;
  int _tries = 0;

  /// Nothing more is sent until something changes.
  bool _givenUp = false;
  bool _closed = false;

  /// Whether a slice of this takes long. Null until one has been made.
  bool? get big => _big;

  DoneSlice? operator [](String what) => _done[what];

  /// What is being sliced ahead just now, or in a moment.
  String? get slicing => _now?.what ?? (_soon == null ? null : _next?.what);

  /// What to slice, the most wanted first. What is being sliced goes on if it is among them, and is stopped if not.
  void want(List<SliceOf> wanted) {
    if (_closed) return;
    final before = [for (final w in _wanted) w.what], after = [for (final w in wanted) w.what];
    final same = before.length == after.length && Iterable<int>.generate(after.length).every((i) => before[i] == after[i]);
    _wanted = wanted;
    if (!same) {
      _givenUp = false;
      _tries = 0;
      _wait();
    }
    if (_now case final now? when !after.contains(now.what)) _stop(keepUpload: wanted.isNotEmpty);
    if (wanted.isEmpty) _runner.dropUploads();
    if (_underWay == null && _soon == null && !_givenUp && _next != null) _soon = Timer(same ? Duration.zero : pause, _begin);
  }

  /// Nothing new for now. What is being sliced goes on: the server puts it behind everything else by itself.
  void hold() {
    _wait();
    _wanted = const [];
  }

  void _wait() {
    _soon?.cancel();
    _soon = null;
  }

  SliceOf? get _next => _wanted.where((w) => !_done.containsKey(w.what) && !_failed.contains(w.what)).firstOrNull;

  Future<void> _begin() async {
    _soon = null;
    final next = _next;
    if (next == null || _underWay != null || _closed) return;
    final run = SliceRun(background: true);
    final slice = _runner.slice(run, printer: next.printer, filament: next.filament, quality: next.quality, settings: next.settings, items: next.items);
    _now = next;
    _underWay = (run: run, result: slice);
    bool mine() => identical(_underWay?.run, run);
    try {
      final result = await slice;
      if (!mine()) return;
      _tries = 0;
      keep(next, result, run.jobId!, took: run.took);
    } on SliceStopped {
      return;
    } catch (error) {
      if (!mine()) return;
      _runner.forget(run.jobId);
      final code = error is SlicerApiException ? error.code : '';
      if (_onlyThisStop.contains(code)) {
        _failed.add(next.what);
        _big ??= run.took > bigFrom;
      } else if (_passing.contains(code) && ++_tries < _mostTries) {
        _soon = Timer(Duration(seconds: math.min(5 << _tries, 60)), _begin);
      } else {
        _givenUp = true;
      }
    }
    _now = null;
    _underWay = null;
    onChange();
  }

  void _stop({bool keepUpload = false}) {
    if (_underWay case final now?) _runner.stop(now.run, keepUpload: keepUpload);
    _now = null;
    _underWay = null;
  }

  /// Hands over the slice of [what] if it is on its way: somebody is waiting for it now.
  SliceUnderWay? take(String what) {
    if (_now?.what != what) return null;
    final taken = _underWay;
    _now = null;
    _underWay = null;
    return taken;
  }

  /// Keeps a finished slice, whoever asked for it.
  void keep(SliceOf of, SliceResult result, String jobId, {required Duration took}) {
    _enter(of.ground);
    _big ??= took > bigFrom;
    final old = _done.remove(of.what);
    if (old != null && old.jobId != jobId) _runner.forget(old.jobId);
    _done[of.what] = (ground: of.ground, result: result, jobId: jobId, big: _big);
  }

  /// The server no longer has it.
  void lose(String what) => _done.remove(what);

  /// Drops every slice of anything else than [ground], which is what is on the screen, and [others], the plates that are not; but for
  /// those of [shown], the plates' results.
  void tidy({required String ground, Set<String> others = const {}, Set<String> shown = const {}}) {
    _enter(ground);
    final old = [for (final e in _done.entries) if (e.value.ground != ground && !others.contains(e.value.ground) && !shown.contains(e.key)) e.key];
    // The other plates' first.
    final spare = [
      for (final own in [false, true])
        for (final e in _done.entries)
          if ((e.value.ground == ground) == own && !shown.contains(e.key) && !old.contains(e.key)) e.key,
    ];
    final more = _done.length - old.length - _most;
    if (more > 0) old.addAll(spare.take(more));
    for (final what in old) {
      _runner.forget(_done.remove(what)!.jobId);
    }
  }

  void _enter(String ground) {
    if (ground == _ground) return;
    _ground = ground;
    // Back where something was sliced already, there may be nothing left to slice that would tell.
    _big = _done.values.where((done) => done.ground == ground).firstOrNull?.big;
    _failed.clear();
  }

  /// Stops, and tells the server to drop everything.
  void close() {
    _closed = true;
    _wait();
    _stop();
    _runner.dropUploads();
    for (final done in _done.values) {
      _runner.forget(done.jobId);
    }
    _done.clear();
  }
}
