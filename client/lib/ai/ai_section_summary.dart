// The server's section catalogue (`GET /document/sections`) in the few lines the AI's prompt has room for.
//
// Some 2,300 sizes are sold, far too many to send with every turn: each family gets a sample of its common sizes, spread from
// the smallest to the largest, and sizes that differ only in their last number are written as one ("40x40x2.5/3/4"). A name
// that is not there is refused by the dry run with the nearest real ones, so a sample is enough.

/// The most entries a family gets (more of those that frames are usually made of, in carbon steel), and the most last
/// numbers in one entry.
const int _usual = 24;
const int _other = 8;
const int _ends = 5;

/// `''` when [catalogue] has no families.
String summarizeSectionCatalogue(Map<String, dynamic> catalogue) {
  final families = [for (final f in (catalogue['families'] as List?) ?? const []) f as Map<String, dynamic>];
  if (families.isEmpty) return '';
  final materials = {
    for (final m in (catalogue['materials'] as List?) ?? const []) (m as Map)['id'] as String: m['name'] as String,
  };
  final ids = {for (final f in families) f['id'] as String};

  final lines = <String>[];
  for (final family in families) {
    final id = family['id'] as String;
    // A hot finished tube has its cold formed one's names: one line says both.
    if (id.endsWith('_hot') && ids.contains('${id.substring(0, id.length - 4)}_cold')) continue;
    final sizes = [for (final s in family['sizes'] as List) s as Map<String, dynamic>];
    final common = [for (final s in sizes) if (s['common'] == true) s['name'] as String];
    // IPE, HEA, HEB, UPE and UPN mark none as common: some of each all the same.
    final names = common.isNotEmpty ? common : [for (final s in sizes) s['name'] as String];
    final usual = common.isNotEmpty && !id.startsWith('alu_') && !id.startsWith('ss_');
    final grades = [for (final m in (family['materials'] as List?) ?? const []) materials[m] ?? m];
    final hot = id.endsWith('_cold') && ids.contains('${id.substring(0, id.length - 5)}_hot')
        ? '; hot finished: family "${id.substring(0, id.length - 5)}_hot"'
        : '';
    lines.add(
      '  * ${family['name']} (${grades.join(', ')}$hot): ${_spread(_grouped(names), usual ? _usual : _other).join(', ')}',
    );
  }
  return lines.join('\n');
}

/// "SHS 40x40x2.5", "SHS 40x40x3" as "SHS 40x40x2.5/3". Names in inches or gauges stay as they are.
List<String> _grouped(List<String> names) {
  final groups = <String, List<String>>{};
  for (var name in names) {
    final imperial = name.contains('"') || name.contains('SWG');
    if (!imperial) name = name.replaceAll(' x ', 'x'); // the server reads a name with or without spaces
    final at = imperial ? -1 : name.lastIndexOf('x');
    final ends = groups[at < 0 ? name : name.substring(0, at)] ??= [];
    if (at >= 0) ends.add(name.substring(at + 1).trim());
  }
  return [
    for (final MapEntry(key: head, value: ends) in groups.entries)
      ends.isEmpty ? head : '${head}x${_spread(ends, _ends).join('/')}',
  ];
}

/// At most [most] of [all], the first and the last among them.
List<String> _spread(List<String> all, int most) {
  if (all.length <= most) return all;
  return [for (var i = 0; i < most; i++) all[(i * (all.length - 1) / (most - 1)).round()]];
}
