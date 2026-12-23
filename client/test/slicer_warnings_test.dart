// The warnings: each rule just inside and just outside its limit, what is said about a profile's own settings, and that fixes fix.
import 'package:didsa_cad_client/slicer/print_warnings.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:flutter_test/flutter_test.dart';

const _cube = (name: 'cube.stl', heightMm: 20.0, narrowestMm: 20.0, longestMm: 20.0);

/// The stock Ender's own figures, as the server gave them on 23 Dec 2026.
PrinterDetails _printer({String name = 'Creality Ender-3 V2 Neo 0.4 nozzle', double nozzle = 0.4, List<double> layers = const [0.12, 0.16, 0.2, 0.24], double start = 0.2}) => PrinterDetails(
      id: 'p',
      maker: 'Creality',
      name: name,
      nozzleMm: nozzle,
      outline: const [(x: 0, y: 0), (x: 220, y: 0), (x: 220, y: 220), (x: 0, y: 220)],
      excluded: const [],
      heightMm: 250,
      maxNozzleC: 260,
      maxBedC: 100,
      limitsConfirmed: true,
      qualities: [for (final h in layers) PrintQuality(id: '$h', name: '$h', layerHeightMm: h)],
      defaultQuality: '$start',
    );

Filament _filament([String type = 'PLA', double? low = 190, double? high = 230]) => Filament(id: 'f', name: 'Generic $type', type: type, nozzleLowC: low, nozzleHighC: high);

const Map<String, Object> _own = {
  'layer_height_mm': 0.2, 'speed_mm_s': 50.0, 'walls': 3, 'infill_percent': 15.0, 'nozzle_c': 220.0, 'bed_c': 60.0, 'supports': 'off', 'bed_grip': 'auto', //
};

void main() {
  List<PrintWarning> warn(
    Map<String, Object> changed, {
    PrinterDetails? printer,
    Filament? filament,
    Map<String, Object> own = _own,
    double? flow = 12,
    List<PartShape> parts = const [_cube],
    bool? needed,
  }) {
    final p = printer ?? _printer(), f = filament ?? _filament(), d = SlicerDefaults(settings: own, wallLineMm: 0.425, filamentGCm3: 1.24, maxFlowMm3S: flow);
    List<PrintWarning> ask(Map<String, Object> settings) => printWarnings(printer: p, filament: f, defaults: d, settings: settings, parts: parts, supportsNeeded: needed);
    final settings = {...own, ...changed};
    final found = ask(settings);
    for (final w in found) {
      expect('${w.text} ${w.cost}', isNot(contains(' will fail')));
      expect([w.title, w.text, w.cost], everyElement(isNotEmpty));
      if (w.fix case final fix?) {
        // Bed grip helps against warping, and does not do away with it.
        final left = ask({...settings, ...fix.changes}).where((after) => after.id == w.id && (w.id != 'warping' || after.fix != null));
        expect(left, isEmpty, reason: 'the fix for ${w.id} clears it');
      }
    }
    expect(found.map((w) => w.level.index), orderedEquals(found.map((w) => w.level.index).toList()..sort((a, b) => b - a)), reason: 'the worst first');
    return found;
  }

  /// `id level` of each.
  List<String> ids(List<PrintWarning> all) => [for (final w in all) '${w.id} ${w.level.name}'];

  test("the Ender's own settings: nothing for a plain box, only supports for the bracket", () {
    expect(warn({}), isEmpty);
    expect(warn({}, needed: false), isEmpty);
    const bracket = (name: 'bracket.stl', heightMm: 40.0, narrowestMm: 40.0, longestMm: 60.0);
    expect(ids(warn({}, parts: const [bracket], needed: true)), ['supports-needed red']);
    expect(warn({'supports': 'on'}, parts: const [bracket], needed: true), isEmpty);
    expect(warn({}, parts: const []), isEmpty);
  });

  test("a profile's own settings are never called odd, however they are", () {
    const odd = {'layer_height_mm': 0.2, 'speed_mm_s': 300.0, 'walls': 1, 'infill_percent': 0.0, 'nozzle_c': 250.0, 'bed_c': 0.0, 'supports': 'off', 'bed_grip': 'off'};
    expect(warn({}, own: odd, printer: _printer(name: 'Other', nozzle: 0.2, layers: [0.2]), flow: 5), isEmpty);
    // And a height the maker offers is not called thin or weak.
    final tiny = _printer(layers: [0.08, 0.2, 0.32]);
    expect(warn({'layer_height_mm': 0.08}, printer: tiny), isEmpty);
    expect(ids(warn({'layer_height_mm': 0.32}, printer: tiny)), ['thick-layers yellow']);
  });

  test('layers', () {
    expect(warn({'layer_height_mm': 0.26}), isEmpty);
    expect(ids(warn({'layer_height_mm': 0.27})), ['thick-layers yellow']);
    expect(ids(warn({'layer_height_mm': 0.3})), ['thick-layers yellow']);
    expect(ids(warn({'layer_height_mm': 0.31})), ['thick-layers orange']);
    expect(warn({'layer_height_mm': 0.1}), isEmpty);
    expect(ids(warn({'layer_height_mm': 0.09})), ['thin-layers orange']);
    expect(ids(warn({'layer_height_mm': 0.19}, printer: _printer(nozzle: 0.8, layers: [0.4], start: 0.4))), ['thin-layers orange']);
  });

  test('walls and infill', () {
    expect(warn({'walls': 2}), isEmpty);
    expect(ids(warn({'walls': 1})), ['one-wall orange']);
    expect(warn({'infill_percent': 10.0}), isEmpty);
    expect(ids(warn({'infill_percent': 9.0})), ['little-infill orange']);
    expect(ids(warn({'walls': 2, 'infill_percent': 10.0})), ['weak orange']);
    expect(warn({'walls': 2, 'infill_percent': 11.0}), isEmpty);
    expect(warn({'walls': 6, 'infill_percent': 80.0}), isEmpty);
    expect(warn({'walls': 2, 'infill_percent': 10.0}).single.causes, {'walls', 'infill_percent'});
  });

  test('speed', () {
    expect(warn({'speed_mm_s': 65.0}), isEmpty);
    expect(ids(warn({'speed_mm_s': 66.0})), ['fast yellow']);
    expect(ids(warn({'speed_mm_s': 87.0})), ['fast yellow']);
    expect(ids(warn({'speed_mm_s': 88.0})), ['fast orange']);
    expect(ids(warn({'speed_mm_s': 125.0})), ['fast orange']);
    expect(ids(warn({'speed_mm_s': 126.0})), ['fast red']);
    expect(warn({'speed_mm_s': 10.0}), isEmpty);
  });

  test('more plastic than the filament lets through', () {
    // A 0.425 x 0.2 mm line is 0.0764 mm²: 12 mm³ a second is 157 mm/s.
    expect(ids(warn({'speed_mm_s': 156.0})), ['fast red']);
    final over = warn({'speed_mm_s': 158.0});
    expect(ids(over), ['fast red', 'flow yellow']);
    expect(over.last.text, contains('157 mm/s'));
    // A thicker line: 0.24 mm takes 0.0896 mm², so 12 mm³ a second is 133 mm/s.
    final quick = {..._own, 'speed_mm_s': 130.0};
    expect(warn({'layer_height_mm': 0.24}, own: quick), isEmpty);
    expect(ids(warn({'layer_height_mm': 0.24, 'speed_mm_s': 135.0}, own: quick)), ['flow yellow']);
    // A printer whose own speed already asks for more: only asking for more still counts, and the fix is not below its own.
    final faster = {..._own, 'speed_mm_s': 250.0};
    expect(warn({}, own: faster), isEmpty);
    final more = warn({'speed_mm_s': 260.0}, own: faster);
    expect(ids(more), ['flow yellow']);
    expect(more.single.fix!.changes['speed_mm_s'], 250);
  });

  test('temperature', () {
    expect(warn({'nozzle_c': 190.0}), isEmpty);
    expect(ids(warn({'nozzle_c': 189.0})), ['temperature orange']);
    expect(ids(warn({'nozzle_c': 180.0})), ['temperature orange']);
    expect(ids(warn({'nozzle_c': 179.0})), ['temperature red']);
    expect(warn({'nozzle_c': 230.0}), isEmpty);
    expect(ids(warn({'nozzle_c': 231.0})), ['temperature orange']);
    expect(ids(warn({'nozzle_c': 241.0})), ['temperature red']);
    // No range in its profile: the server gives the usual temperature twice.
    expect(warn({'nozzle_c': 245.0}, filament: _filament('TPU', 220, 220)), isEmpty);
    // A profile that prints above its own range: cooler, towards the range, is not odd.
    final silk = _filament('PLA', 190, 210);
    expect(warn({'nozzle_c': 215.0}, filament: silk), isEmpty);
    expect(ids(warn({'nozzle_c': 221.0}, filament: silk)), ['temperature orange']);
  });

  test('the shape: tall and narrow, and thinner than the nozzle', () {
    PartShape part(double height, double narrow) => (name: 'post.stl', heightMm: height, narrowestMm: narrow, longestMm: narrow);
    expect(warn({'bed_grip': 'off'}, parts: [part(40, 10)]), isEmpty);
    expect(ids(warn({'bed_grip': 'off'}, parts: [part(41, 10)])), ['tall-and-narrow orange']);
    expect(ids(warn({'bed_grip': 'off'}, parts: [part(80, 10)])), ['tall-and-narrow orange']);
    expect(ids(warn({'bed_grip': 'off'}, parts: [part(81, 10)])), ['tall-and-narrow red']);
    expect(warn({'bed_grip': 'off'}, parts: [part(20, 1)]), isEmpty, reason: 'too low to matter');
    expect(warn({'bed_grip': 'auto'}, parts: [part(200, 10)]), isEmpty, reason: 'the slicer decides');
    expect(warn({}, parts: [part(10, 0.4)]), isEmpty);
    expect(ids(warn({}, parts: [part(10, 0.39)])), ['thinner-than-nozzle red']);
    expect(warn({}, parts: [part(0, 0)]), isEmpty);
    expect(warn({'bed_grip': 'off'}, parts: [_cube, part(90, 10)]).single.text, startsWith('post.stl'));
  });

  test('plastics that warp: never red, on any printer, and orange only for a large part', () {
    PartShape long(double mm) => (name: 'tray.stl', heightMm: 10, narrowestMm: 50, longestMm: mm);
    for (final type in ['ABS', 'ASA', 'PA', 'PC', 'PA-CF', 'ABS-GF', 'PC-ABS-FR', 'PA6', 'PAHT-CF']) {
      for (final printer in [_printer(), _printer(name: 'Acme Box 0.4 nozzle')]) {
        final small = warn({}, filament: _filament(type), printer: printer, parts: [_cube, long(100)]);
        expect(ids(small), ['warping yellow'], reason: type);
        expect(small.single.text, allOf(contains('an enclosed printer is recommended'), contains('Small parts usually suffer less')));
        expect(small.single.causes, {kFilamentCause});
        expect(small.single.fix, isNull);
        final large = warn({}, filament: _filament(type), printer: printer, parts: [_cube, long(100.1)]);
        expect(ids(large), ['warping orange'], reason: type);
        expect(large.single.text, isNot(contains('Small parts')));
        expect(large.single.cost, allOf(contains('bed grip'), contains('no moving air')));
      }
    }
    final loose = warn({'bed_grip': 'off'}, filament: _filament('ABS')).single;
    expect(loose.level, WarningLevel.yellow);
    expect(loose.fix?.changes, {'bed_grip': 'on'});
    expect(loose.causes, {kFilamentCause, SettingName.bedGrip});
    expect(ids(warn({}, filament: _filament('ABS'), parts: const [])), ['warping yellow']);
    for (final type in ['PLA', 'PLA-CF', 'PETG', 'PCTG', 'TPU', 'PVA', 'PP', '']) {
      expect(warn({}, filament: _filament(type), parts: [long(200)]), isEmpty, reason: type);
    }
  });

  test('missing figures never crash and never warn', () {
    const wild = <String, Object>{'layer_height_mm': 0.9, 'speed_mm_s': 900.0, 'walls': 0, 'infill_percent': 0.0, 'nozzle_c': 400.0};
    expect(warn(wild, own: const {}, printer: _printer(layers: const []), flow: null), isEmpty);
    expect(printWarnings(printer: _printer(nozzle: 0), filament: _filament('', null, null), defaults: const SlicerDefaults(settings: {}, wallLineMm: 0, filamentGCm3: 0), settings: const {}), isEmpty);
    expect(printWarnings(printer: _printer(), filament: _filament(), defaults: const SlicerDefaults(settings: _own, wallLineMm: 0.425, filamentGCm3: 1), settings: const {'walls': 'many', 'speed_mm_s': double.nan}), isEmpty);
    expect(ids(warn({'speed_mm_s': 200.0}, flow: null)), ['fast red']);
    expect(warn({'nozzle_c': 180.0}, filament: _filament('PLA', null, 230)), isEmpty);
  });
}
