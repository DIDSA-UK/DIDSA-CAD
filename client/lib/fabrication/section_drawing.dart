import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../api/fabrication_api.dart';

/// [value] mm without needless zeros.
String mmText(double value) => value.toStringAsFixed(3).replaceFirst(RegExp(r'\.?0+$'), '');

/// The arc from [start] over [mid] to [end] as points; the straight line if the three are in one.
List<vm.Vector2> arcPoints(vm.Vector2 start, vm.Vector2 mid, vm.Vector2 end) {
  final a = mid - start, b = end - start;
  final d = 2 * (a.x * b.y - a.y * b.x);
  if (d.abs() < 1e-9) return [start, end];
  final centre = start + vm.Vector2(b.y * a.length2 - a.y * b.length2, a.x * b.length2 - b.x * a.length2) / d;
  double angle(vm.Vector2 p) => math.atan2(p.y - centre.y, p.x - centre.x);
  double upTo(double from, double to) => (to - from) % (2 * math.pi);
  final from = angle(start);
  // Counterclockwise when the middle comes before the end that way round.
  final toEnd = upTo(from, angle(end));
  final sweep = upTo(from, angle(mid)) < toEnd ? toEnd : toEnd - 2 * math.pi;
  final radius = (start - centre).length;
  const steps = 12;
  return [
    for (var i = 0; i <= steps; i++)
      centre + vm.Vector2(math.cos(from + sweep * i / steps), math.sin(from + sweep * i / steps)) * radius,
  ];
}

/// A section to scale, with its height, width and wall.
class SectionDrawing extends StatelessWidget {
  const SectionDrawing({super.key, required this.outline, required this.dims, this.height = 150});

  final SectionOutline outline;
  final Map<String, double> dims;
  final double height;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      height: height,
      width: double.infinity,
      child: CustomPaint(
        painter: _SectionPainter(
          outline: outline,
          dims: dims,
          fill: theme.colorScheme.primary.withValues(alpha: 0.35),
          line: theme.colorScheme.onSurface,
          words: theme.textTheme.bodySmall!.copyWith(color: theme.colorScheme.onSurface),
        ),
      ),
    );
  }
}

/// The wall thicknesses of a section in words, below its drawing.
String wallsText(Map<String, double> dims) => [
      if (dims['t'] case final t?) 't = ${mmText(t)}',
      if (dims['tw'] case final t?) 'web ${mmText(t)}',
      if (dims['tf'] case final t?) 'flange ${mmText(t)}',
      if (dims['ro'] case final r? when r > 0) 'r = ${mmText(r)}',
      if (dims['r'] case final r? when r > 0) 'r = ${mmText(r)}',
      if (dims['r1'] case final r? when r > 0) 'r = ${mmText(r)}',
    ].join('   ');

class _SectionPainter extends CustomPainter {
  _SectionPainter({required this.outline, required this.dims, required this.fill, required this.line, required this.words});

  final SectionOutline outline;
  final Map<String, double> dims;
  final Color fill;
  final Color line;
  final TextStyle words;

  @override
  void paint(Canvas canvas, Size size) {
    final loops = [
      for (final loop in outline.loops)
        [for (final p in loop) ...p.mid == null ? [p.start, p.end] : arcPoints(p.start, p.mid!, p.end)],
    ];
    final points = [for (final l in loops) ...l];
    if (points.isEmpty) return;
    var low = points.first.clone(), high = points.first.clone();
    for (final p in points) {
      vm.Vector2.min(low, p, low);
      vm.Vector2.max(high, p, high);
    }
    final box = high - low;
    // Room for the height at the right and the width below.
    const right = 64.0, below = 30.0, edge = 8.0;
    final room = Rect.fromLTRB(right, edge, size.width - right, size.height - below);
    if (room.width <= 0 || room.height <= 0) return;
    final scale = math.min(room.width / math.max(box.x, 1e-6), room.height / math.max(box.y, 1e-6));
    final middle = (low + high) / 2;
    Offset at(vm.Vector2 p) => room.center + Offset((p.x - middle.x) * scale, (middle.y - p.y) * scale);

    final path = Path()..fillType = PathFillType.evenOdd;
    for (final l in loops) {
      path.addPolygon([for (final p in l) at(p)], true);
    }
    canvas.drawPath(path, Paint()..color = fill);
    canvas.drawPath(
        path,
        Paint()
          ..color = line
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2);

    final thin = Paint()
      ..color = line.withValues(alpha: 0.6)
      ..strokeWidth = 1;
    final lowRight = at(vm.Vector2(high.x, low.y)), highRight = at(high), lowLeft = at(low);
    void dimension(Offset a, Offset b, Offset away, String text) {
      final a2 = a + away, b2 = b + away;
      canvas.drawLine(a, a2 + away * 0.25, thin);
      canvas.drawLine(b, b2 + away * 0.25, thin);
      canvas.drawLine(a2, b2, thin);
      final label = TextPainter(text: TextSpan(text: text, style: words), textDirection: TextDirection.ltr)..layout();
      final centre = (a2 + b2) / 2;
      label.paint(
          canvas,
          away.dx != 0
              ? centre + Offset(5, -label.height / 2)
              : centre + Offset(-label.width / 2, 1));
      label.dispose();
    }

    final round = dims['d'] != null;
    if (!round) dimension(highRight, lowRight, const Offset(12, 0), mmText(box.y));
    dimension(lowLeft, lowRight, const Offset(0, 10), '${round ? 'Ø ' : ''}${mmText(box.x)}');
  }

  @override
  bool shouldRepaint(_SectionPainter old) => old.outline != outline || old.fill != fill || old.line != line || old.words != words;
}
