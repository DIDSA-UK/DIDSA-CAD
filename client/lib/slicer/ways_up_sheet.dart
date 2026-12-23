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
    builder: (context) => _WaysUpSheet(slicer: slicer, search: search),
  );
  if (chosen != null) slicer.chooseWayUp(search, chosen);
  search.stop();
}

class _WaysUpSheet extends StatefulWidget {
  const _WaysUpSheet({required this.slicer, required this.search});

  final SlicerController slicer;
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
                  Text(
                    [
                      'The part sliced standing in different ways, with your settings. Supports are added only where they are needed.',
                      if (widget.slicer.parts.length > 1) 'The times are for this part alone.',
                      if (widget.slicer.linkedTo(_search.part).isNotEmpty) 'Its copies are turned with it.',
                    ].join(' '),
                    style: quiet,
                  ),
                  if (_search.searching) const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator(key: ValueKey('ways-up-busy'))),
                  if (_search.ways == null && _search.searching) Padding(padding: const EdgeInsets.only(top: 12), child: Text('Looking for ways up…', style: quiet)),
                  const SizedBox(height: 12),
                  // Named, so that the pictures are not drawn again when the lines round them come and go.
                  LayoutBuilder(key: const ValueKey('ways-up-cards'), builder: (context, box) {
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

/// A small still picture of a part on its patch of plate, from the same side as the plate is first seen. No 3D needed.
class PartPicture extends StatefulWidget {
  const PartPicture({super.key, required this.positions, required this.placement});

  final Float32List positions;
  final Placement placement;

  @override
  State<PartPicture> createState() => _PartPictureState();
}

class _PartPictureState extends State<PartPicture> {
  late final PictureOf _of = PictureOf(widget.placement);
  ui.Image? _image;

  @override
  void initState() {
    super.initState();
    unawaited(_draw());
  }

  Future<void> _draw() async {
    final pixels = await _of.draw(widget.positions, stop: () => !mounted);
    if (!mounted) return;
    ui.decodeImageFromPixels(pixels, PictureOf.width, PictureOf.height, ui.PixelFormat.rgba8888, (image) {
      if (!mounted) return image.dispose();
      setState(() => _image = image);
    });
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(painter: _PicturePainter(_of, _image), size: Size.infinite);
}

/// Draws a part into pixels, the nearest surface in front. Every triangle is used: some of them would look like dust for a detailed part.
class PictureOf {
  PictureOf(this.placement) {
    final corners = [
      for (final p in placement.outline)
        for (final z in [0.0, placement.foot.height]) _spot(p.x, p.y, z),
    ];
    var box = corners.isEmpty ? Rect.zero : Rect.fromPoints(corners.first, corners.first);
    for (final p in corners) {
      box = box.expandToInclude(Rect.fromPoints(p, p));
    }
    _scale = math.min((width - 2 * _margin) / math.max(box.width, 1e-6), (height - 2 * _margin) / math.max(box.height, 1e-6));
    _move = const Offset(width / 2, height / 2) - box.center * _scale;
    patch = [for (final p in placement.outline) _spot(p.x, p.y, 0) * _scale + _move];
  }

  static const int width = 400, height = 212, _margin = 14;

  /// As many triangles as fit between two pictures of the screen.
  static const int _atOnce = 40000;

  static const double _turn = -2.05, _tilt = 0.5;
  static final double _rx = -math.sin(_turn), _ry = math.cos(_turn);
  static final double _ex = math.cos(_tilt) * math.cos(_turn), _ey = math.cos(_tilt) * math.sin(_turn), _ez = math.sin(_tilt);
  static final double _ux = -_ez * _ry, _uy = _ez * _rx, _uz = _ex * _ry - _ey * _rx;

  static Offset _spot(double x, double y, double z) => Offset(_rx * x + _ry * y, -(_ux * x + _uy * y + _uz * z));

  final Placement placement;

  /// The ground it covers, in the picture's pixels.
  late final List<Offset> patch;
  late final double _scale;
  late final Offset _move;

  /// RGBA, clear where the part is not.
  Future<Uint8List> draw(Float32List mesh, {bool Function()? stop}) async {
    final colors = Uint32List(width * height), near = Float64List(width * height)..fillRange(0, width * height, double.negativeInfinity);
    final m = placement.rows;
    final sx = Float64List(3), sy = Float64List(3), depth = Float64List(3), at = Float64List(9);
    for (var t = 0; t * 9 + 8 < mesh.length; t++) {
      if (t > 0 && t % _atOnce == 0) {
        await Future<void>.delayed(Duration.zero);
        if (stop?.call() ?? false) return Uint8List.sublistView(colors);
      }
      for (var k = 0; k < 3; k++) {
        final i = t * 9 + k * 3, x = mesh[i], y = mesh[i + 1], z = mesh[i + 2];
        final px = m[0] * x + m[1] * y + m[2] * z + m[3], py = m[4] * x + m[5] * y + m[6] * z + m[7], pz = m[8] * x + m[9] * y + m[10] * z + m[11];
        at[k * 3] = px;
        at[k * 3 + 1] = py;
        at[k * 3 + 2] = pz;
        sx[k] = (_rx * px + _ry * py) * _scale + _move.dx;
        sy[k] = -(_ux * px + _uy * py + _uz * pz) * _scale + _move.dy;
        depth[k] = _ex * px + _ey * py + _ez * pz;
      }
      final ax = at[3] - at[0], ay = at[4] - at[1], az = at[5] - at[2], bx = at[6] - at[0], by = at[7] - at[1], bz = at[8] - at[2];
      final nx = ay * bz - az * by, ny = az * bx - ax * bz, nz = ax * by - ay * bx;
      final length = math.sqrt(nx * nx + ny * ny + nz * nz);
      if (length == 0) continue;
      // Lit from above and the left. Which way a triangle is wound does not matter: only the side towards the eye is seen.
      final facing = _ex * nx + _ey * ny + _ez * nz < 0 ? -1 : 1;
      final grey = ((0.62 + facing * (0.33 * nz - 0.18 * nx - 0.05 * ny) / length).clamp(0.2, 1.0) * 215).round();
      final color = 0xFF000000 | (grey + 12) << 16 | (grey + 6) << 8 | grey; // the bytes in memory are red, green, blue, alpha
      void put(int x, int y, double z) {
        final i = y * width + x;
        if (z <= near[i]) return;
        near[i] = z;
        colors[i] = color;
      }

      // Its middle always, so that a mesh thinned for drawing still closes up.
      final mx = (sx[0] + sx[1] + sx[2]) / 3, my = (sy[0] + sy[1] + sy[2]) / 3;
      if (mx >= 0 && mx < width && my >= 0 && my < height) put(mx.floor(), my.floor(), (depth[0] + depth[1] + depth[2]) / 3);
      final area = (sx[1] - sx[0]) * (sy[2] - sy[0]) - (sy[1] - sy[0]) * (sx[2] - sx[0]);
      if (area.abs() < 1e-9) continue;
      final left = math.max(0, (math.min(sx[0], math.min(sx[1], sx[2])) - 0.5).ceil()), right = math.min(width - 1, (math.max(sx[0], math.max(sx[1], sx[2])) - 0.5).floor());
      final top = math.max(0, (math.min(sy[0], math.min(sy[1], sy[2])) - 0.5).ceil()), bottom = math.min(height - 1, (math.max(sy[0], math.max(sy[1], sy[2])) - 0.5).floor());
      for (var y = top; y <= bottom; y++) {
        for (var x = left; x <= right; x++) {
          final cx = x + 0.5, cy = y + 0.5;
          final b = ((cx - sx[0]) * (sy[2] - sy[0]) - (cy - sy[0]) * (sx[2] - sx[0])) / area;
          final c = ((sx[1] - sx[0]) * (cy - sy[0]) - (sy[1] - sy[0]) * (cx - sx[0])) / area;
          if (b < -1e-9 || c < -1e-9 || b + c > 1 + 1e-9) continue;
          put(x, y, depth[0] + b * (depth[1] - depth[0]) + c * (depth[2] - depth[0]));
        }
      }
    }
    return Uint8List.sublistView(colors);
  }
}

class _PicturePainter extends CustomPainter {
  const _PicturePainter(this.of, this.image);

  final PictureOf of;
  final ui.Image? image;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFF1B2128));
    final scale = math.min(size.width / PictureOf.width, size.height / PictureOf.height);
    if (scale <= 0) return;
    canvas
      ..translate((size.width - PictureOf.width * scale) / 2, (size.height - PictureOf.height * scale) / 2)
      ..scale(scale)
      ..drawPath(Path()..addPolygon(of.patch, true), Paint()..color = const Color(0xFF3AA7DC).withValues(alpha: 0.45));
    if (image case final image?) canvas.drawImage(image, Offset.zero, Paint()..filterQuality = FilterQuality.medium);
  }

  @override
  bool shouldRepaint(_PicturePainter old) => old.image != image;
}
