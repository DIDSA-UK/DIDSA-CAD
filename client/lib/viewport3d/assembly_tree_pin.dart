import 'dart:math' as math;

/// How an indent guide crosses a row (F16): the whole height, down to the middle (the parent's last child), or from below the row's own chevron.
enum AssemblyTreeGuideKind { through, end, start }

/// B5 (`docs/assembly-tree-overhaul-scope.md` 10.6, section 5 "Phone, deep trees"): which ancestors the phone sheet pins to the top of its
/// list while it scrolls, as in a contact list's section headers.
///
/// Pure arithmetic over the rows' depths (the rows are in the visible-rows order, so a row's subtree is the rows after it that are deeper).
/// A row is *pinned* when it has listed children, its natural place has scrolled above the slot it would stack at, and some of its subtree
/// still shows below the stack. Its slot is its level (the number of ancestors it has) times the row height, so the pinned rows are always
/// one unbroken chain: every ancestor of a pinned row is pinned too.
class AssemblyTreePinIndex {
  /// [depths] are the listed rows' depths in order (the root row, when it is listed, included: only the differences matter).
  AssemblyTreePinIndex(List<int> depths)
      : _level = List<int>.filled(depths.length, 0),
        _parent = List<int>.filled(depths.length, -1),
        _end = List<int>.filled(depths.length, 0),
        _lastChild = List<int>.filled(depths.length, -1) {
    final stack = <int>[]; // indices of the open ancestors, shallowest first
    for (var i = 0; i < depths.length; i++) {
      while (stack.isNotEmpty && depths[stack.last] >= depths[i]) {
        _end[stack.removeLast()] = i;
      }
      _parent[i] = stack.isEmpty ? -1 : stack.last;
      if (_parent[i] >= 0) _lastChild[_parent[i]] = i;
      _level[i] = stack.length;
      stack.add(i);
    }
    for (final i in stack) {
      _end[i] = depths.length;
    }
  }

  final List<int> _level;
  final List<int> _parent;
  final List<int> _end;
  final List<int> _lastChild;

  int get length => _level.length;

  /// The number of rows above [index] it hangs from (0 for a top-level row).
  int levelOf(int index) => _level[index];

  /// The index of [index]'s parent row, or -1.
  int parentOf(int index) => _parent[index];

  /// The index after the last row of [index]'s subtree.
  int endOf(int index) => _end[index];

  /// Whether the row after [index] is below it (it has listed children).
  bool hasChildren(int index) => _end[index] > index + 1;

  /// F16 (X5): the indent guides row [index] draws, outermost first: one thin vertical line per ancestor level, running from the parent down to its
  /// last listed child. [ancestor] is the index of the row whose line it is; [kind] says how the line crosses [index]'s own row:
  /// [AssemblyTreeGuideKind.through] (the whole row height), [AssemblyTreeGuideKind.end] (down to the row's middle: [index] is that parent's last
  /// child) or, for [index]'s own line, [AssemblyTreeGuideKind.start] (from below its chevron to the bottom, when it has listed children). A row
  /// deeper in a last child's subtree has no line of that last child's parent (the line ended at the child).
  List<({int ancestor, AssemblyTreeGuideKind kind})> guidesFor(int index) {
    final guides = <({int ancestor, AssemblyTreeGuideKind kind})>[];
    final chain = <int>[];
    for (var a = _parent[index]; a >= 0; a = _parent[a]) {
      chain.add(a);
    }
    for (final a in chain.reversed) {
      final last = _lastChild[a];
      if (last > index) {
        guides.add((ancestor: a, kind: AssemblyTreeGuideKind.through));
      } else if (last == index) {
        guides.add((ancestor: a, kind: AssemblyTreeGuideKind.end));
      }
    }
    if (hasChildren(index)) guides.add((ancestor: index, kind: AssemblyTreeGuideKind.start));
    return guides;
  }

  /// The indices of the pinned rows for a list scrolled by [offset] px, outermost first, at most [maxPinned] of them (the deepest when there
  /// are more: they are the ones that say where you are). Row `i` is drawn at slot `k` (`k * rowHeight` from the top) for its place `k` in the
  /// returned list.
  List<int> pinnedAt(double offset, double rowHeight, {int maxPinned = 1 << 20}) {
    final n = _level.length;
    if (n == 0 || rowHeight <= 0 || maxPinned <= 0) return const [];
    final s = math.max(0.0, offset) / rowHeight;
    // C0 (10.8 item 3): with more ancestors than [maxPinned] the chain keeps the deepest, and they are drawn from the first slot. A kept ancestor
    // is therefore tested against the slot it is drawn at (its place in the chain), not the slot its level would give it: tested at a lower
    // slot, one whose own row was still on screen got pinned too and showed twice. [skip] is how many outer levels the chain leaves out.
    var skip = 0;
    while (true) {
      final chain = _chainFrom(s, skip);
      if (chain.length <= maxPinned) return chain;
      skip += chain.length - maxPinned;
    }
  }

  /// The chain of pinned rows from level [skip] down, row `k` of it drawn at slot `k`.
  List<int> _chainFrom(double s, int skip) {
    final n = _level.length;
    final chain = <int>[];
    for (var level = skip;; level++) {
      final slot = level - skip;
      // The last row whose top is strictly above this slot: the one a row for the slot would be the ancestor (or self) of.
      final q = math.min((s + slot).ceil() - 1, n - 1);
      if (q < 0 || _level[q] < level) break;
      var e = q;
      while (_level[e] > level) {
        e = _parent[e];
      }
      // Its subtree must still show below the stack (below this slot and the row itself).
      if (!hasChildren(e) || _end[e] <= s + slot + 1) break;
      chain.add(e);
    }
    return chain;
  }
}
