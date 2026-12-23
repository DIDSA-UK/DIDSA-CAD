// The app's own check of a file for the printer: what passes, and everything that must not.
import 'package:didsa_cad_client/slicer/my_profiles.dart';
import 'package:didsa_cad_client/slicer/offline/gcode_safety.dart';
import 'package:flutter_test/flutter_test.dart';

SafetyLimits limits({double nozzleC = 260, double bedC = 100}) => SafetyLimits(
    width: 220, depth: 220, height: 250, nozzleC: nozzleC, bedC: bedC, speedMmS: 120, accelerationMmS2: 1000, nozzleMm: 0.4, retractionMm: 5, retractionSpeedMmS: 40);

const List<String> good = [
  'G21', 'G90', 'M83', 'M220 S100', 'M221 S100', 'M107', 'M140 S60', 'M104 S150', 'M190 S60', 'G28', 'G29', //
  'G1 Z10 F300', 'M109 S210', 'M204 P300 T300', 'G92 E0', //
  'G1 X10 Y3 F6000', 'G1 Z0.2 F300', 'G1 X70 E4 F900', 'G1 E-5 F2400', //
  ';LAYER_CHANGE', 'G1 X100 Y100 F7200', 'G1 E5 F2400', 'G1 X120 E0.7 F1200', 'G1 Y120 E0.7', 'M106 S255', //
  'M104 S0', 'M140 S0', 'M107', 'G1 E-2 F1800', 'G1 Z20 F300', 'G1 X5 Y215 F6000', 'M84 ; motors off', kLastLine, //
];

/// [good] with one line put before another, or in its place.
List<String> with_(String line, {String? before, String? instead}) {
  final out = [...good], at = out.indexOf(before ?? instead!);
  if (at < 0) throw StateError('the test names a line that is not there');
  if (instead != null) out.removeAt(at);
  return out..insert(at, line);
}

List<String> without(String line) {
  if (!good.contains(line)) throw StateError('the test names a line that is not there');
  return [for (final l in good) if (l != line) l];
}

Matcher refused([String? why]) => throwsA(isA<UnsafeGcode>().having((e) => e.why, 'why', why == null ? isNotEmpty : contains(why)));

void main() {
  const print1 = 'G1 X120 E0.7 F1200', print2 = 'G1 Y120 E0.7';

  test('a plain print passes, and is counted', () {
    final sums = checkGcode(good, limits());
    expect(sums.filamentMm, closeTo(5.4, 1e-9));
    expect(sums.lines, good.length);
    expect(sums.seconds, greaterThan(240));
  });

  group('refused:', () {
    final bad = <String, (List<String>, String)>{
      'a nozzle that is too hot': (with_('M109 S261', instead: 'M109 S210'), 'nozzle to 261'),
      'also only for a moment': (with_('M104 S400', before: print1), 'nozzle to 400'),
      'a plate that is too hot': (with_('M190 S101', instead: 'M190 S60'), 'plate to 101'),
      'less than nothing': (with_('M104 S-5', before: print1), 'nozzle'),
      'no homing': (without('G28'), 'homes'),
      'a move before homing': (with_('G1 X10 Y10 F600', before: 'G28'), 'homes'),
      'homing one way only': (with_('G28 X', instead: 'G28'), 'G28'),
      'homing during the print': (with_('G28', before: print1), 'middle'),
      'off the plate to the right': (with_('G1 X220.1 E0.7 F1200', instead: print1), 'off the plate'),
      'off the plate to the left': (with_('G1 X-1 E0.7 F1200', instead: print1), 'off the plate'),
      'off the back': (with_('G1 Y221', before: print1), 'off the plate'),
      'back down into the print': (['G1 Z0.4 F300', print1, 'G1 Z0.3 F300'].fold(without(print1), (all, line) => [...all]..insert(all.indexOf(print2), line)), 'goes down'),
      'filament pulled back too fast': (with_('G1 E-5 F2500', instead: 'G1 E-5 F2400'), 'back too fast'),
      'above the printer': (with_('G1 Z251 F300', before: print1), 'height'),
      'into the plate': (with_('G1 Z-0.1 F300', before: print1), 'height'),
      'on the plate itself': (with_('G1 Z0 F300', before: print1), 'height'),
      'a nozzle left on': (without('M104 S0'), 'heater'),
      'a plate left on': (without('M140 S0'), 'heater'),
      'a heater turned on again at the end': (with_('M104 S50', before: 'M84 ; motors off'), 'heater'),
      'a fan left on': ([for (final (i, l) in good.indexed) if (l != 'M107' || i < 10) l], 'fan'),
      'motors left on': (without('M84 ; motors off'), 'motors'),
      'printing cold': (without('M109 S210'), 'hot'),
      'printing with the nozzle turned off': (with_('M104 S0', before: print1), 'hot'),
      'waiting for a cold nozzle': (with_('M109 S20', instead: 'M109 S210'), 'cold'),
      'printing on a plate that is not warm yet': (without('M190 S60'), 'plate is warm'),
      'waited, but not for long enough': (with_('M104 S210', before: 'M204 P300 T300')..[good.indexOf('M109 S210')] = 'M109 S150', 'hot'),
      'the same for the plate': (with_('M190 S0', instead: 'M190 S60')..insert(9, 'M140 S60'), 'plate is warm'),
      'nothing printed': ([for (final l in good) if (!l.contains('E') || l.startsWith(';')) l], 'nothing'),
      'cut off half way': (good.sublist(0, 24), 'cut off'),
      'cut off after the heaters': (good.sublist(0, good.length - 1), 'cut off'),
      'something after the end': ([...good, 'M104 S200'], 'after its end'),
      'a last line that is only nearly there': ([...good.sublist(0, good.length - 1), '; end of pri'], 'cut off'),
      'a chamber heater': (with_('M141 S60', before: print1), 'M141'),
      'waiting for a chamber': (with_('M191 S60', before: print1), 'M191'),
      'M568': (with_('M568 P0 S300', before: print1), 'M568'),
      'M303': (with_('M303 E0 S250 C8', before: print1), 'M303'),
      'a macro': (with_('SET_HEATER_TEMPERATURE HEATER=extruder TARGET=300', before: print1), 'does not allow'),
      'settings saved in the printer': (with_('M500', before: print1), 'M500'),
      'higher limits': (with_('M203 X500', before: print1), 'M203'),
      'a file on the card': (with_('M23 other.gco', before: print1), 'M23'),
      'an arc': (with_('G2 X110 Y110 I5 J5 E0.1', before: print1), 'G2'),
      'inches': (with_('G20', before: print1), 'G20'),
      'places counted from the last': (with_('G91', before: print1), 'G91'),
      'filament counted from the start': (with_('M82', before: print1), 'M82'),
      'another tool': (with_('T1', before: print1), 'T1'),
      'a moved zero point': (with_('G92 X0', before: print1), 'G92'),
      'too fast': (with_('G1 X120 E0.7 F7300', instead: print1), 'faster'),
      'too fast on the way': (with_('G1 X50 F60000', before: print1), 'faster'),
      'too fast upwards': (with_('G1 Z5 F9000', before: print1), 'faster'),
      'no speed at all': (with_('G1 X120 E0.7 F0', instead: print1), 'faster'),
      'filament pushed too fast': (with_('G1 E5 F2500', instead: 'G1 E5 F2400'), 'too fast'),
      'speeding up too hard': (with_('M204 P5000 T300', instead: 'M204 P300 T300'), 'harder'),
      'every speed doubled': (with_('M220 S200', instead: 'M220 S100'), 'speed of everything'),
      'every line thicker': (with_('M221 S300', before: print1), 'flow of everything'),
      'no units': (without('G21'), 'units'),
      'no G90': (without('G90'), 'units'),
      'no M83': (without('M83'), 'units'),
      'filament with no move': (with_('G1 E30 F1200', before: print2), 'without moving'),
      'filament pulled right out': (with_('G1 E-60 F1200', before: print2), 'too far'),
      'pulled out bit by bit': (['G1 E-4 F1200', 'G1 E-4'].fold(good, (l, more) => [...l]..insert(l.indexOf(print2), more)), 'too far'),
      'far too much plastic': (with_('G1 X120 E20 F1200', instead: print1), 'far more plastic'),
      'printing while pulled back': (without('G1 E5 F2400'), 'pulled back'),
      'a sideways move from nowhere': (without('G1 Z10 F300'), 'known height'),
      'one axis from nowhere': (with_('G1 X10 F6000', instead: 'G1 X10 Y3 F6000'), 'not known'),
      'a move after the motors are off': ([...good]..insert(good.length - 1, 'G1 X10'), 'motors are off'),
      'heat after the motors are off': ([...good]..insert(good.length - 1, 'M104 S200'), 'motors are off'),
      'no temperature': (with_('M104', before: print1), 'M104'),
      'another way to wait': (with_('M109 R210', instead: 'M109 S210'), 'M109'),
      'a temperature twice': (with_('M104 S200 S400', before: print1), 'M104'),
      'a number that is none': (with_('G1 X1e3', before: print1), 'G1'),
      'not a number': (with_('G1 XNaN', before: print1), 'G1'),
      'two commands on a line': (with_('G1 X100 M104 S400', before: print1), 'G1'),
      'small letters': (with_('m104 s400', before: print1), 'does not allow'),
      'a line number': (with_('N5 M104 S400*33', before: print1), 'N5'),
      'no space': (with_('M104S400', before: print1), 'M104S400'),
      'a hidden line end': (with_('; note\rM104 S400', before: print1), 'no printer knows'),
      'a zero in the text': (with_('G1 X1\x00', before: print1), 'no printer knows'),
      'other letters': (with_('; caf\u00e9', before: print1), 'no printer knows'),
      'a fan that is none': (with_('M106 S300', instead: 'M106 S255'), 'fan'),
      'an empty file': (const [], 'cut off'),
    };
    bad.forEach((name, it) => test(name, () => expect(() => checkGcode(it.$1, limits()), refused(it.$2))));
  });

  test('no printer may go above what any may, whatever its own limits say', () {
    final wild = limits(nozzleC: 900, bedC: 900);
    expect(wild.nozzleC, kHardestNozzleC);
    expect(wild.bedC, kHardestBedC);
    expect(() => checkGcode(with_('M109 S301', instead: 'M109 S210'), wild), refused('nozzle to 301'));
    expect(() => limits(nozzleC: double.nan), throwsArgumentError);
  });

  test('a comment is no command', () => checkGcode(with_('; M104 S400', before: print1), limits()));

  test('it says where', () {
    try {
      checkGcode(with_('M500', before: 'G90'), limits());
      fail('passed');
    } on UnsafeGcode catch (e) {
      expect(e.line, 2);
    }
  });
}
