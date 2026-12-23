/// The ways up side by side: a picture of each, its time, its plastic, and whether it needs supports. Tapping one uses it.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../layout/adaptive_sheet.dart';
import 'part_placement.dart';
import 'slicer_controller.dart';
import 'slicer_format.dart';
import 'ways_up.dart';

/// Closing it stops the search.
Future<void> showWaysUp(BuildContext context, SlicerController slicer) async {
  final search = slicer.findWaysUp();
  if (search == null) return;
  final chosen = await showAdaptiveSheet<WayUp>(
    context: context,
    isScrollControlled: true,
    builder: (context) => _WaysUpSheet(search: search),
  );
  if (chosen != null) slicer.chooseWayUp(search, chosen);
  search.stop();
}

class _WaysUpSheet extends StatefulWidget {
  const _WaysUpSheet({required this.search});

  final WaysUpSearch search;

  @override
  State<_WaysUpSheet> createState() => _WaysUpSheetState();
}

class _WaysUpSheetState extends State<_WaysUpSheet> {
  WaysUpSearch get _search => widget.search;

  @override
  void initState() {
    super.initState();
    unawaited(_search.search());
  }

  @override
  Widget build(BuildContext context) => SafeArea(
        child: ListenableBuilder(
          listenable: _search,
          builder: (context, _) {
            final quiet = TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant);
            final ways = _search.ways ?? const <WayUp>[];
            final verdict = _verdict();
            return SingleChildScrollView(
              key: const ValueKey('ways-up'),
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('Best way up', style: Theme.of(context).textTheme.titleLarge),
                  const SizedBox(height: 4),
                  Text('The part sliced standing in different ways, with your settings. Supports are added only where they are needed.', style: quiet),
                  if (_search.searching) const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator(key: ValueKey('ways-up-busy'))),
                  if (_search.ways == null && _search.searching) Padding(padding: const EdgeInsets.only(top: 12), child: Text('Looking for ways up…', style: quiet)),
                  const SizedBox(height: 12),
                  LayoutBuilder(builder: (context, box) {
                    const gap = 10.0;
                    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
                    final columns = (box.maxWidth / (140 * scale)).floor().clamp(1, 3);
                    final width = (box.maxWidth - gap * (columns - 1)) / columns;
                    return Wrap(
                      spacing: gap,
                      runSpacing: gap,
                      children: [for (final (i, way) in ways.indexed) SizedBox(width: width, child: _card(context, i, way))],
                    );
                  }),
                  if (_search.problem case final problem?) ...[
                    const SizedBox(height: 12),
                    Text(problem.message, key: const ValueKey('ways-up-problem'), style: TextStyle(color: Theme.of(context).colorScheme.error)),
                    Align(alignment: Alignment.centerLeft, child: TextButton(key: const ValueKey('ways-up-retry'), onPressed: _search.search, child: const Text('Try again'))),
                  ],
                  if (verdict != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(verdict, key: const ValueKey('ways-up-verdict'))),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(key: const ValueKey('ways-up-close'), onPressed: () => Navigator.of(context).pop(), child: Text(_search.searching ? 'Cancel' : 'Close')),
                  ),
                ],
              ),
            );
          },
        ),
      );

  String? _verdict() {
    if (!_search.finished) return null;
    final ways = _search.ways!, best = _search.fastest;
    if (ways.isEmpty) return 'No way up fits this printer.';
    if (ways.length == 1 && ways.single.isNow) return 'There is no other way up to try.';
    if (best == null) return 'None of these could be sliced.';
    if (best.isNow) return 'No other way up is faster than how it stands now.';
    return 'Tap one to use it. A faster print is not always the stronger or the better-looking one.';
  }

  Widget _card(BuildContext context, int index, WayUp way) {
    final theme = Theme.of(context);
    final small = TextStyle(fontSize: 12, color: theme.colorScheme.onSurfaceVariant);
    final result = way.result;
    final best = _search.finished && _search.ways!.length > 1 && identical(way, _search.fastest);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(8),
      side: BorderSide(color: best ? theme.colorScheme.primary : theme.dividerColor, width: best ? 2 : 1),
    );
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      shape: shape,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('way-up-$index'),
        onTap: result == null ? null : () => Navigator.of(context).pop(way),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: 96, child: PartPicture(positions: _search.part.model.mesh.positions, placement: way.placement)),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(way.note, style: small),
                  if (result != null) ...[
                    Text(formatPrintTime(result.seconds), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                    Text(formatGrams(result.grams), style: small),
                    Text(way.supports ? 'With supports' : 'No supports', style: small),
                    if (best) Text('Fastest', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: theme.colorScheme.primary)),
                  ] else if (way.problem case final problem?)
                    Text(problem.message, style: small.copyWith(color: theme.colorScheme.error))
                  else if (_search.searching)
                    Text('Slicing…', style: small)
                  // Nothing to compare it with.
                  else if (_search.problem != null)
                    Text('Not sliced', style: small),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A small still picture of a part on its patch of plate, from the same side as the plate is first seen. Plain canvas, no 3D.
class PartPicture extends StatefulWidget {
  const PartPicture({super.key, required this.positions, required this.placement});

  final Float32List positions;
  final Placement placement;

  @override
  State<PartPicture> createState() => _PartPictureState();
}

class _PartPictureState extends State<PartPicture> {
  late final _Picture _picture = _Picture(widget.positions, widget.placement);

  @override
  void dispose() {
    _picture.vertices.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(painter: _PicturePainter(_picture), size: Size.infinite);
}

class _Picture {
  _Picture(Float32List mesh, Placement at) {
    const turn = -2.05, tilt = 0.5;
    final right = [-math.sin(turn), math.cos(turn), 0.0];
    final toEye = [math.cos(tilt) * math.cos(turn), math.cos(tilt) * math.sin(turn), math.sin(tilt)];
    final up = [
      toEye[1] * right[2] - toEye[2] * right[1],
      toEye[2] * right[0] - toEye[0] * right[2],
      toEye[0] * right[1] - toEye[1] * right[0],
    ];
    double along(List<double> way, double x, double y, double z) => way[0] * x + way[1] * y + way[2] * z;
    Offset spot(double x, double y, double z) {
      final p = Offset(along(right, x, y, z), -along(up, x, y, z));
      bounds = bounds == null ? Rect.fromPoints(p, p) : bounds!.expandToInclude(Rect.fromPoints(p, p));
      return p;
    }

    patch = [for (final p in at.outline) spot(p.x, p.y, 0)];
    // A large mesh shows well enough by some of its triangles.
    const most = 20000;
    final triangles = mesh.length ~/ 9, step = math.max(1, (triangles / most).ceil()), count = (triangles / step).ceil();
    final m = at.rows;
    final points = Float32List(count * 6), depths = Float64List(count), shades = Int32List(count);
    final c = List.filled(9, 0.0);
    for (var i = 0; i < count; i++) {
      final from = i * step * 9;
      for (var k = 0; k < 3; k++) {
        final x = mesh[from + k * 3], y = mesh[from + k * 3 + 1], z = mesh[from + k * 3 + 2];
        for (var row = 0; row < 3; row++) {
          c[k * 3 + row] = m[row * 4] * x + m[row * 4 + 1] * y + m[row * 4 + 2] * z + m[row * 4 + 3];
        }
        final p = spot(c[k * 3], c[k * 3 + 1], c[k * 3 + 2]);
        points[i * 6 + k * 2] = p.dx;
        points[i * 6 + k * 2 + 1] = p.dy;
        depths[i] += along(toEye, c[k * 3], c[k * 3 + 1], c[k * 3 + 2]);
      }
      final ax = c[3] - c[0], ay = c[4] - c[1], az = c[5] - c[2], bx = c[6] - c[0], by = c[7] - c[1], bz = c[8] - c[2];
      final nx = ay * bz - az * by, ny = az * bx - ax * bz, nz = ax * by - ay * bx;
      final length = math.sqrt(nx * nx + ny * ny + nz * nz);
      // Lit from above and the left. Which way a triangle is wound does not matter: only the side towards the eye is ever seen.
      final facing = along(toEye, nx, ny, nz) < 0 ? -1 : 1;
      final light = length == 0 ? 0.5 : 0.62 + facing * (0.33 * nz - 0.18 * nx - 0.05 * ny) / length;
      final grey = (light.clamp(0.2, 1.0) * 215).round();
      shades[i] = 0xFF000000 | grey << 16 | (grey + 6) << 8 | (grey + 12);
    }
    final order = List.generate(count, (i) => i)..sort((a, b) => depths[a].compareTo(depths[b]));
    final sorted = Float32List(count * 6), colors = Int32List(count * 3);
    for (final (to, i) in order.indexed) {
      sorted.setRange(to * 6, to * 6 + 6, points, i * 6);
      colors.fillRange(to * 3, to * 3 + 3, shades[i]);
    }
    vertices = ui.Vertices.raw(ui.VertexMode.triangles, sorted, colors: colors);
  }

  late final ui.Vertices vertices;
  late final List<Offset> patch;
  Rect? bounds;
}

class _PicturePainter extends CustomPainter {
  const _PicturePainter(this.picture);

  final _Picture picture;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFF1B2128));
    final bounds = picture.bounds;
    if (bounds == null || bounds.longestSide <= 0) return;
    final scale = math.min((size.width - 16) / math.max(bounds.width, 1e-6), (size.height - 16) / math.max(bounds.height, 1e-6));
    if (scale <= 0) return;
    canvas
      ..translate(size.width / 2, size.height / 2)
      ..scale(scale)
      ..translate(-bounds.center.dx, -bounds.center.dy)
      ..drawPath(Path()..addPolygon(picture.patch, true), Paint()..color = const Color(0xFF3AA7DC).withValues(alpha: 0.45))
      ..drawVertices(picture.vertices, BlendMode.dst, Paint());
  }

  @override
  bool shouldRepaint(_PicturePainter old) => old.picture != picture;
}
