/// Which way up prints best: asks the server for ways worth trying, slices each one with the settings on the screen, and keeps what it
/// finds side by side. It changes nothing on the plate: the user picks one, or none.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'part_placement.dart';
import 'slice_runner.dart';
import 'slicer_api.dart';
import 'slicer_part.dart';

class WayUp {
  WayUp({required this.placement, required this.note, this.isNow = false, this.middle});

  /// Where it was sliced, or will be.
  Placement placement;

  /// The server's own place for it, in the middle of the plate, when [placement] is another: a rim or supports may not fit there.
  Placement? middle;
  final String note;

  /// How the part stands on the plate already.
  final bool isNow;

  /// Of the slice without supports if it does not need them, otherwise of the one with.
  SliceResult? result;
  bool supports = false;

  /// How long the server worked on it.
  Duration took = Duration.zero;

  /// Why this one could not be sliced. The others may still be.
  SlicerApiException? problem;

  /// The finished job, kept on the server while this is on the screen.
  String? jobId;
}

/// Problems with one way up. Any other problem (no connection, a full queue) would meet the rest too, and stops the search.
const Set<String> _onlyThisWay = {'slicer_failed', 'empty_layer', 'timed_out', 'unsafe_gcode', 'off_plate', 'too_tall'};

/// As close as the server's own rule for two ways up being the same: 5 degrees.
const double _sameWay = 0.9962;

class WaysUpSearch extends ChangeNotifier {
  WaysUpSearch({
    required this.runner,
    required this.part,
    required this.printer,
    required this.filament,
    required this.quality,
    required Map<String, Object> settings,
    required this.now,
    required this.stand,
    this.model,
    this.onOver,
  }) : settings = Map.unmodifiable(settings);

  final SliceRunner runner;
  final PlatePart part;
  final String printer;
  final String filament;
  final String quality;
  final Map<String, Object> settings;

  /// How it stands, or null when it does not fit there.
  final Placement? now;

  /// Makes placements of a matrix from the server: the one to try, and the server's own if that is another.
  final Future<({Placement at, Placement? middle})> Function(List<double> matrix) stand;

  /// Makes a file of the part as it is on the plate, when that is not the size, or the side, of its model.
  final Future<LoadedModel> Function()? model;

  /// Called when it has been stopped.
  final void Function()? onOver;

  /// Null until the server has said which are worth trying. The first is how it stands now.
  List<WayUp>? ways;
  bool searching = false;

  /// Why the search stopped early. [search] goes on from there.
  SlicerApiException? problem;

  SliceRun? _run;
  bool _over = false;

  /// Until [stop].
  bool get running => !_over;

  Iterable<WayUp> get _sliced => (ways ?? const <WayUp>[]).where((w) => w.result != null);

  WayUp? get fastest => _sliced.fold<WayUp?>(null, (best, w) => best == null || w.result!.seconds < best.result!.seconds ? w : best);

  /// Every way has been sliced, or could not be.
  bool get finished => ways != null && !searching && problem == null;

  /// What [way] was sliced with.
  Map<String, Object> settingsOf(WayUp way) => _with(supports: way.supports);

  Map<String, Object> _with({required bool supports}) => {...settings, SettingName.supports: supports ? 'on' : 'off'};

  Future<void> search() async {
    if (searching || _over) return;
    searching = true;
    problem = null;
    _tell();
    try {
      final all = ways ??= await _ask();
      _tell();
      // One at a time: the server's queue is everybody's. With one way there is nothing to compare.
      for (final way in all.length < 2 && now != null ? const <WayUp>[] : all) {
        if (way.result != null || way.problem != null) continue;
        try {
          await _sliceWhereItFits(way);
        } on SlicerApiException catch (e) {
          if (!_onlyThisWay.contains(e.code)) rethrow;
          way.problem = e;
        }
        _tell();
      }
    } on SliceStopped {
      return;
    } on SlicerApiException catch (e) {
      problem = e;
    } catch (e) {
      problem = SlicerApiException('disk', message: "Couldn't read the part again: $e");
    }
    searching = false;
    _tell();
  }

  Future<List<WayUp>> _ask() async {
    final run = _run = SliceRun();
    final sized = await model?.call(), asked = sized ?? part.model;
    final List<WayUpAnswer> answers;
    try {
      if (_over) throw const SliceStopped();
      answers = await runner.withModels(run, {asked}, () => runner.api.orient(printer: printer, modelId: asked.modelId!));
    } finally {
      unawaited(sized?.stl.delete().then((_) {}, onError: (_) {}));
    }
    final standing = now;
    final found = [if (standing != null) WayUp(placement: standing, note: 'How it stands now', isNow: true)];
    for (final answer in answers) {
      final m = answer.matrix, up = standing?.tilt;
      if (up != null && m[8] * up[6] + m[9] * up[7] + m[10] * up[8] > _sameWay) continue;
      final place = await stand(m);
      found.add(WayUp(placement: place.at, middle: place.middle, note: answer.note));
      if (_over) throw const SliceStopped();
    }
    return found;
  }

  Future<void> _sliceWhereItFits(WayUp way) async {
    try {
      await _slice(way);
    } on SlicerApiException catch (e) {
      final middle = way.middle;
      if (middle == null || (e.code != 'off_plate' && e.code != 'unsafe_gcode')) rethrow;
      way
        ..placement = middle
        ..middle = null;
      await _slice(way);
    }
  }

  /// Without supports first, since that is quicker and says whether they are needed; then with them, for the time it would really take.
  Future<void> _slice(WayUp way) async {
    for (final supports in [false, true]) {
      final run = _run = SliceRun();
      final SliceResult result;
      try {
        result = await runner.slice(
          run,
          printer: printer,
          filament: filament,
          quality: quality,
          settings: _with(supports: supports),
          items: [(part: part, rows: way.placement.rows)],
        );
      } on SlicerApiException catch (e) {
        // It may still be running, if it was the connection that failed.
        runner.forget(run.jobId);
        // A gap with nothing in it stops Orca, where supports would fill it.
        if (!supports && e.code == 'empty_layer') continue;
        rethrow;
      }
      if (_over) {
        runner.forget(run.jobId);
        throw const SliceStopped();
      }
      if (supports || !result.supportsNeeded) {
        way
          ..result = result
          ..supports = supports
          ..took = run.took
          ..jobId = run.jobId;
        return;
      }
      runner.forget(run.jobId);
    }
  }

  /// Hands over a way's finished job, so that [stop] leaves it on the server.
  String? takeJob(WayUp way) {
    final id = way.jobId;
    way.jobId = null;
    return id;
  }

  void _tell() {
    if (!_over) notifyListeners();
  }

  /// Ends the search and drops its jobs.
  void stop() {
    if (_over) return;
    _over = true;
    if (_run case final run? when searching) runner.stop(run);
    for (final way in ways ?? const <WayUp>[]) {
      runner.forget(takeJob(way));
    }
    onOver?.call();
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }
}
