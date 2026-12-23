// Closed shapes for the offline slicer's tests, as binary STL. All stand on z 0, about the z axis unless said otherwise.
import 'dart:math' as math;
import 'dart:typed_data';

typedef P = (double, double, double);

class Shape {
  final List<P> corners = [];

  void tri(P a, P b, P c) => corners.addAll([a, b, c]);

  void quad(P a, P b, P c, P d) {
    tri(a, b, c);
    tri(a, c, d);
  }

  Shape and(Shape other) => Shape()
    ..corners.addAll(corners)
    ..corners.addAll(other.corners);

  Shape moved(double dx, double dy, [double dz = 0]) => Shape()..corners.addAll([for (final (x, y, z) in corners) (x + dx, y + dy, z + dz)]);

  int get triangles => corners.length ~/ 3;

  double get volume {
    var six = 0.0;
    for (var i = 0; i < corners.length; i += 3) {
      final (ax, ay, az) = corners[i];
      final (bx, by, bz) = corners[i + 1];
      final (cx, cy, cz) = corners[i + 2];
      six += ax * (by * cz - bz * cy) + ay * (bz * cx - bx * cz) + az * (bx * cy - by * cx);
    }
    return six / 6;
  }

  Uint8List get stl {
    final out = ByteData(84 + 50 * triangles)..setUint32(80, triangles, Endian.little);
    for (final (i, (x, y, z)) in corners.indexed) {
      final at = 84 + i ~/ 3 * 50 + 12 + i % 3 * 12;
      out
        ..setFloat32(at, x, Endian.little)
        ..setFloat32(at + 4, y, Endian.little)
        ..setFloat32(at + 8, z, Endian.little);
    }
    return out.buffer.asUint8List();
  }
}

/// Rings of the same number of corners, one above the other, joined up and closed below and above.
Shape stack(List<List<P>> rings) {
  final out = Shape(), n = rings.first.length;
  for (var r = 0; r + 1 < rings.length; r++) {
    for (var i = 0; i < n; i++) {
      final j = (i + 1) % n;
      out.quad(rings[r][i], rings[r][j], rings[r + 1][j], rings[r + 1][i]);
    }
  }
  P middle(List<P> ring) => (ring.map((p) => p.$1).reduce((a, b) => a + b) / n, ring.map((p) => p.$2).reduce((a, b) => a + b) / n, ring.first.$3);
  for (var i = 0; i < n; i++) {
    final j = (i + 1) % n;
    out.tri(middle(rings.first), rings.first[j], rings.first[i]);
    out.tri(middle(rings.last), rings.last[i], rings.last[j]);
  }
  return out;
}

List<P> circle(double r, double z, int n, {double turn = 0, double squeeze = 1}) =>
    [for (var i = 0; i < n; i++) (r * math.cos(2 * math.pi * i / n + turn), squeeze * r * math.sin(2 * math.pi * i / n + turn), z)];

Shape box(double w, double d, double h) => stack([
      for (final z in [0.0, h]) [(-w / 2, -d / 2, z), (w / 2, -d / 2, z), (w / 2, d / 2, z), (-w / 2, d / 2, z)],
    ]);

/// Upright, with [n] sides, as wide at the bottom as [r] and at the top as [top].
Shape cone(double r, double top, double h, {int n = 48, double turn = 0, double squeeze = 1}) => stack([circle(r, 0, n, turn: turn, squeeze: squeeze), circle(top, h, n, turn: turn, squeeze: squeeze)]);

/// A flat piece with one sharp corner, as [long] as that and [degrees] wide there.
Shape wedge(double long, double degrees, double h) {
  final wide = long * math.tan(degrees * math.pi / 180);
  return stack([
    for (final z in [0.0, h]) [(-long / 2, 0.0, z), (long / 2, 0.0, z), (long / 2, wide, z)],
  ]);
}

Shape tube(double r, double hole, double h, {int n = 64}) {
  final out = Shape(), low = circle(r, 0, n), high = circle(r, h, n), inLow = circle(hole, 0, n), inHigh = circle(hole, h, n);
  for (var i = 0; i < n; i++) {
    final j = (i + 1) % n;
    out
      ..quad(low[i], low[j], high[j], high[i])
      ..quad(inLow[j], inLow[i], inHigh[i], inHigh[j])
      ..quad(low[j], low[i], inLow[i], inLow[j])
      ..quad(high[i], high[j], inHigh[j], inHigh[i]);
  }
  return out;
}

/// A ball with its underside cut off flat.
Shape dome(double r, {int n = 48, int rings = 24, double cut = -0.7}) => stack([
      for (var i = 0; i <= rings; i++)
        circle(r * math.sqrt(1 - math.pow(cut + (0.98 - cut) * i / rings, 2)), r * (cut + (0.98 - cut) * i / rings) - r * cut, n),
    ]);

/// An L seen from the side, [wide] along x: a base, a back wall, and a lip on top that hangs over.
Shape lip({double wide = 60, double deep = 40, double high = 40, double thick = 6, double lipOut = 18}) {
  final y = deep / 2;
  final profile = [(-y, 0.0), (y, 0.0), (y, thick), (-y + thick, thick), (-y + thick, high - thick), (-y + thick + lipOut, high - thick), (-y + thick + lipOut, high), (-y, high)];
  const cuts = [(0, 1, 2), (0, 2, 3), (0, 3, 7), (3, 4, 7), (4, 5, 6), (4, 6, 7)];
  P at(double x, int i) => (x, profile[i].$1, profile[i].$2);
  final out = Shape();
  for (final (a, b, c) in cuts) {
    out
      ..tri(at(wide / 2, a), at(wide / 2, b), at(wide / 2, c))
      ..tri(at(-wide / 2, a), at(-wide / 2, c), at(-wide / 2, b));
  }
  for (var i = 0; i < profile.length; i++) {
    final j = (i + 1) % profile.length;
    out.quad(at(-wide / 2, i), at(-wide / 2, j), at(wide / 2, j), at(wide / 2, i));
  }
  return out;
}

/// Ten solids nobody chose, the same every time.
List<(String, Shape)> randomSolids([int seed = 7]) {
  final random = math.Random(seed);
  double from(double low, double high) => low + random.nextDouble() * (high - low);
  return [
    for (var i = 0; i < 10; i++)
      switch (i % 5) {
        0 => ('box $i', box(from(8, 60), from(8, 60), from(3, 40))),
        1 => ('prism $i', cone(from(8, 30), from(8, 30), from(5, 40), n: 3 + random.nextInt(6), turn: from(0, 6), squeeze: from(0.6, 1))),
        2 => ('tube $i', tube(from(14, 30), from(3, 10), from(4, 40))),
        3 => ('dome $i', dome(from(10, 25))),
        _ => ('lip $i', lip(wide: from(20, 60), deep: from(30, 50), high: from(25, 45), thick: from(3, 8), lipOut: from(4, 15))),
      },
  ];
}
