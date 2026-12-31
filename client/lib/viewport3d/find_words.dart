/// How well what was [typed] into a search field finds something called [label], also known by the words of [also]: 0 when the label begins
/// with it, 1 when a word of the label does, 2 when one of the others does; null when it is not found. Every typed word must begin a word.
int? findRank(String typed, String label, [List<String> also = const []]) {
  final asked = _words(typed);
  if (asked.isEmpty) return 0;
  final own = _words(label), all = [...own, for (final a in also) ..._words(a)];
  bool within(List<String> words) => asked.every((q) => words.any((w) => w.startsWith(q)));
  if (!within(all)) return null;
  if (!within(own)) return 2;
  return own.join(' ').startsWith(asked.join(' ')) ? 0 : 1;
}

List<String> _words(String text) => [for (final w in text.toLowerCase().split(RegExp('[^a-z0-9]+'))) if (w.isNotEmpty) w];

/// Those of [things] that [typed] finds, the best first, else in the order they came.
List<T> findIn<T>(String typed, Iterable<T> things, {required String Function(T) label, required List<String> Function(T) also}) {
  final found = [
    for (final (i, thing) in things.indexed)
      if (findRank(typed, label(thing), also(thing)) case final rank?) (rank: rank, at: i, thing: thing),
  ]..sort((a, b) => a.rank != b.rank ? a.rank - b.rank : a.at - b.at);
  return [for (final f in found) f.thing];
}
