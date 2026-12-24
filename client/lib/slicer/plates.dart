/// The plates and what is on them, and how it all was at one moment, for undo.
library;

import 'design_link.dart';
import 'part_placement.dart';
import 'slicer_api.dart';
import 'slicer_part.dart';

/// One plate: its parts, and what its own last slice came to. Only the controller changes it.
class Plate {
  Plate(this.id);

  final int id;
  List<PlatePart> parts = const [];

  SliceResult? result;

  /// Everything [result] was sliced from.
  String? resultOf;

  /// The finished job on the server that [result] is of.
  String? jobId;

  /// Why the last slice or save of it did not work.
  SlicerApiException? problem;

  /// What [problem] and [cancelled] are about: they go when this changes.
  String? about;

  /// The user stopped its slice: nothing is sliced ahead until something changes.
  bool cancelled = false;

  /// Whether supports are needed, as far as the last slice without them could tell, and the ways up that is about: moving a part or turning
  /// it on the plate does not change it.
  bool? _supportsKnown;
  Set<Footprint> _supportsFor = const {};

  Set<Footprint> get _waysUp => {for (final part in parts) part.placement.foot};

  bool? get supportsNeeded {
    final known = _supportsKnown, now = _waysUp;
    if (known == null || now.isEmpty) return null;
    // One part that needs them is enough; and fewer parts than need none, need none.
    return (known ? now.containsAll(_supportsFor) : _supportsFor.containsAll(now)) ? known : null;
  }

  void knowSupports(bool needed) {
    _supportsKnown = needed;
    _supportsFor = _waysUp;
  }

  /// Another slicer has another idea of what hangs.
  void forgetSupports() {
    _supportsKnown = null;
    _supportsFor = const {};
  }

  void dropResult() {
    result = null;
    resultOf = null;
    jobId = null;
  }
}

typedef PartState = ({PlatePart part, LoadedModel model, DesignSource? source, Placement at, String name, int link, bool kept});

PartState _stateOf(PlatePart p) => (part: p, model: p.model, source: p.source, at: p.placement, name: p.name, link: p.link, kept: p.kept);

/// Which parts were on which plate, and how each of them was.
class Layout {
  const Layout(this.plates);

  Layout.of(Iterable<Plate> plates)
      : plates = [
          for (final plate in plates)
            (
              plate: plate,
              parts: [for (final p in plate.parts) _stateOf(p)],
            ),
        ];

  final List<({Plate plate, List<PartState> parts})> plates;

  /// What the parts were made of then: a part may have another model by now.
  Iterable<LoadedModel> get models => plates.expand((p) => p.parts).map((s) => s.model);

  /// Puts everything back as it was, and gives the plates.
  List<Plate> restore() {
    for (final (:plate, :parts) in plates) {
      for (final s in parts) {
        s.part
          ..model = s.model
          ..source = s.source
          ..placement = s.at
          ..name = s.name
          ..link = s.link
          ..kept = s.kept;
      }
      plate.parts = [for (final s in parts) s.part];
    }
    return [for (final p in plates) p.plate];
  }

  Layout moved(Placement Function(Placement at) move) => Layout([
        for (final (:plate, :parts) in plates)
          (
            plate: plate,
            parts: [for (final s in parts) (part: s.part, model: s.model, source: s.source, at: move(s.at), name: s.name, link: s.link, kept: s.kept)],
          ),
      ]);

  bool sameAs(Layout other) {
    if (plates.length != other.plates.length) return false;
    for (final (i, p) in plates.indexed) {
      final q = other.plates[i];
      if (p.plate != q.plate || p.parts.length != q.parts.length) return false;
      for (final (k, a) in p.parts.indexed) {
        final b = q.parts[k];
        if (a.part != b.part || a.model != b.model || !a.at.sameAs(b.at) || a.name != b.name || a.link != b.link || a.kept != b.kept) return false;
      }
    }
    return true;
  }
}

/// How things were before a step, and which plate was on the screen before it and after. [supports] is there when the step also changed that
/// setting: choosing a way up can.
typedef Step = ({Layout layout, Object? supports, int before, int after});

/// A name like [name] that none of [taken] has: "bracket.stl", then "bracket 2.stl".
String freshName(String name, Set<String> taken) {
  if (!taken.contains(name)) return name;
  final dot = name.lastIndexOf('.');
  final (base, ending) = dot > 0 ? (name.substring(0, dot), name.substring(dot)) : (name, '');
  final plain = base.replaceFirst(RegExp(r' \d+$'), '');
  for (var i = 2;; i++) {
    if (!taken.contains('$plain $i$ending')) return '$plain $i$ending';
  }
}
