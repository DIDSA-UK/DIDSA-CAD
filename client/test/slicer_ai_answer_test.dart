// What an AI answers, read as something nobody can trust. Every answer here is made up: no real AI was asked.
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:didsa_cad_client/slicer/ai_answer.dart';
import 'package:didsa_cad_client/slicer/ai_request.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_slicer.dart';

Map<String, dynamic> _good() => {
      'didsa_slicer_answer': 1,
      'task': 'tune',
      'for': {'printer': 'Acme One', 'filament': 'Acme PLA'},
      'changes': [
        {'name': 'infill_percent', 'to': 25, 'why': 'Stronger.'},
        {'name': 'infill_pattern', 'to': 'gyroid', 'why': 'Holds { and } and "all" ways.'},
      ],
    };

Matcher _refuses(String says) => throwsA(isA<FormatException>().having((e) => e.message, 'message', contains(says)));

void main() {
  test('found by itself, in a block, in talk, and with the mark last', () {
    final json = jsonEncode(_good()), last = _good()..remove('didsa_slicer_answer');
    for (final text in [
      json,
      const JsonEncoder.withIndent('  ').convert(_good()),
      '\ufeff$json\n',
      'Sure! Here it is:\n```json\n$json\n```\nGood luck {with} the print.',
      'For a 5" pipe {see below} I would say: $json That "should" do.',
      jsonEncode({...last, 'didsa_slicer_answer': 1}),
    ]) {
      final answer = readAiAnswer(text);
      expect((answer.job, answer.about.printer, answer.about.filament), (AiJob.tune, 'Acme One', 'Acme PLA'));
      expect(answer.changes, [(name: 'infill_percent', to: 25, why: 'Stronger.'), (name: 'infill_pattern', to: 'gyroid', why: 'Holds { and } and "all" ways.')]);
    }
  });

  test('anything else in it, and all of it is refused', () {
    Map<String, dynamic> change(Map<String, Object?> one) => {..._good(), 'changes': [one]};
    for (final (json, says) in <(Map<String, dynamic>, String)>[
      ({..._good(), 'start_gcode': 'M104 S400'}, 'start_gcode'),
      ({..._good(), 'didsa_slicer_answer': 2}, 'another version'),
      ({..._good(), 'didsa_slicer_answer': '1'}, 'another version'),
      ({..._good(), 'task': 'delete'}, 'what it is an answer to'),
      ({..._good(), 'for': 'Acme'}, 'which printer'),
      ({..._good(), 'for': {'printer': 'Acme One', 'path': '/etc/passwd'}}, 'path'),
      ({..._good(), 'changes': {'infill_percent': 20}}, 'what to change'),
      ({..._good(), 'changes': ['infill']}, 'cannot be read'),
      ({..._good(), 'changes': List.filled(101, {'name': 'a', 'to': 1})}, 'far more'),
      (change({'name': 'infill_percent', 'to': 20, 'gcode': 'G28'}), 'gcode'),
      (change({'name': 7, 'to': 20}), 'cannot be read'),
      (change({'name': 'infill_percent', 'to': 20, 'why': ['x']}), 'cannot be read'),
      for (final to in [true, null, ['a'], {'M104': 'S400'}, 1e9, 'G28 ; ${'and then some more code ' * 4}']) (change({'name': 'infill_percent', 'to': to}), 'neither a number nor'),
      ({..._good(), 'changes': [{'name': 'a', 'to': 1}, {'name': 'a', 'to': 2}]}, 'twice'),
    ]) {
      expect(() => readAiAnswer(jsonEncode(json)), _refuses(says), reason: jsonEncode(json));
    }
    expect(() => readAiAnswer(jsonEncode(_good()).replaceFirst('25', '1e999')), _refuses('neither a number'));
  });

  test('no answer, half an answer, two answers, and far too much', () {
    final json = jsonEncode(_good());
    expect(() => readAiAnswer(''), _refuses('no answer for the slicer'));
    expect(() => readAiAnswer('I am sorry, I cannot help with that.'), _refuses('no answer for the slicer'));
    expect(() => readAiAnswer('{"steps": []}'), _refuses('no answer for the slicer'));
    expect(() => readAiAnswer(json.substring(0, json.length - 20)), _refuses('not complete'));
    expect(() => readAiAnswer('$json\n${json.replaceFirst('25', '35')}'), _refuses('more than one'));
    expect(() => readAiAnswer(json + ' ' * kMostAnswerLetters), _refuses('far too long'));
    // Nested so deeply that anything that goes in after it would fall over.
    final deep = '${'[' * 40000}${']' * 40000}';
    expect(() => readAiAnswer('{"didsa_slicer_answer":1,"task":"tune","for":{"printer":"a"},"changes":[{"name":"a","to":$deep}]}'), throwsFormatException);
    final braces = Stopwatch()..start();
    expect(() => readAiAnswer('${'{' * 90000}"didsa_slicer_answer"'), _refuses('not complete'));
    expect(braces.elapsed, lessThan(const Duration(seconds: 10)));
  });

  test('the reason is one line of plain text, and numbers have three decimals', () {
    final answer = readAiAnswer(jsonEncode({
      ..._good(),
      'changes': [
        {'name': 'a', 'to': 0.20049999, 'why': 'Line one\nline\u202e two\u0007 ${'long ' * 200}'},
        {'name': 'b', 'to': 210.0},
      ],
    }));
    final [a, b] = answer.changes;
    expect((a.to, b.to, b.why), (0.2, 210, ''));
    expect(a.why, startsWith('Line one line two long'));
    expect(a.why.length, lessThanOrEqualTo(301));
    expect(plainText('😀' * 200, most: 5), '😀😀…');
  });

  test('for another job, printer or filament, or with a change that cannot be, it is refused with the reason', () {
    final answer = readAiAnswer(jsonEncode(_good()));
    void check({AiJob job = AiJob.tune, String printer = 'Acme One', String filament = 'Acme PLA', Map<String, String?> refused = const {}}) =>
        checkAnswer(answer, job: job, printer: printer, filament: filament, refuse: (_) => refused);
    check();
    check(printer: ' acme  ONE ');
    expect(() => check(job: AiJob.printer), _refuses('the settings of a print'));
    expect(() => check(printer: 'Acme Two'), _refuses('another printer: Acme One. Here it is Acme Two.'));
    expect(() => check(filament: 'Acme ABS'), _refuses('another filament: Acme PLA'));
    expect(() => check(refused: {'infill_percent': 'Too much.', 'infill_pattern': null}), _refuses('infill percent'.replaceAll(' ', '_')));
    expect(() => check(refused: {'infill_percent': 'Too much.'}), _refuses('25: Too much.'));
  });

  group('the request', () {
    final request = AiRequest(
      job: AiJob.tune,
      printer: 'Acme One',
      filament: 'Acme PLA',
      wish: 'Strong',
      settings: const [
        AskedSetting(name: 'infill_percent', label: 'Infill', help: 'How much.', unit: '%', value: 15.0, usual: 15.0, low: 0, high: 100),
        AskedSetting(name: 'infill_pattern', label: 'Pattern', help: '', value: 'grid', words: [(value: 'grid', label: 'Grid', help: 'Quick.'), (value: 'gyroid', label: 'Gyroid', help: '')]),
      ],
      parts: const [AskedPart(size: [10, 20, 30.12345], copies: 2, volumeCm3: 6)],
      pictures: [Uint8List.fromList([1, 2, 3])],
      models: [boxStl(1, 2, 3)],
    );

    test('its own example is an answer that can be read', () {
      final answer = readAiAnswer(request.message);
      expect((answer.job, answer.about.printer, answer.changes.single.name, answer.changes.single.to), (AiJob.tune, 'Acme One', 'infill_percent', 15));
    });

    test('the zip has every file, and each can be read', () {
      final zip = ZipDecoder().decodeBytes(request.toZip());
      expect([for (final f in zip.files) f.name], ['README_FOR_AI.md', 'request.json', 'base_profile.json', 'settings_reference.json', 'part-1.stl', 'picture-1.png']);
      Object? read(String name) => jsonDecode(utf8.decode(zip.findFile(name)!.content as List<int>));
      expect(read('base_profile.json'), {'infill_percent': 15, 'infill_pattern': 'grid'});
      expect((read('request.json')! as Map)['parts'], [{'width_depth_height_mm': [10, 20, 30.123], 'copies': 2, 'volume_cm3': 6}]);
      final [infill, pattern] = read('settings_reference.json')! as List;
      expect(infill, {'name': 'infill_percent', 'called': 'Infill', 'meaning': 'How much.', 'unit': '%', 'now': 15, 'lowest': 0, 'highest': 100});
      expect((pattern as Map)['one_of'], {'grid': 'Grid. Quick.', 'gyroid': 'Gyroid'});
      final readme = utf8.decode(zip.findFile('README_FOR_AI.md')!.content as List<int>);
      expect(whatMustNotGo(readme), isNull);
    });

    test('volume and overhang of a box and a box on a stalk', () {
      const upright = <double>[1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0];
      final box = measured(boxPositions(10, 20, 30), upright);
      expect(box.volume, closeTo(6, 1e-3));
      expect(box.overhang, 0);
      expect(measured(boxPositions(10, 20, 30, at: [0, 0, 5]), upright).overhang, closeTo(2, 1e-6));
      // Tipped over: another side looks down.
      expect(measured(boxPositions(10, 20, 30, at: [5, 0, 0]), const [0, 0, 1, 0, 0, 1, 0, 0, -1, 0, 0, 20]).overhang, closeTo(6, 1e-6));
      // In a mirror the top is still the top.
      const mirrored = <double>[-1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0];
      expect(measured(boxPositions(10, 20, 30), mirrored).overhang, 0);
      expect(measured(boxPositions(10, 20, 30, at: [0, 0, 5]), mirrored).overhang, closeTo(2, 1e-6));
    });
  });

  test('keys, addresses and paths are found, and ordinary words are not', () {
    const secrets = ['https://cad.example.test/', 'cad.example.test', 'hunter22', 'abc'];
    for (final text in [
      'see https://shop.test/x', 'www.shop.test', 'my server at 192.168.1.20', 'localhost:8000', 'me@home.test', //
      r'C:\Users\me\part.stl', '/home/me/part.stl', r'\\nas\parts', 'in ~/data/x', 'key sk-${'a1' * 12}', //
      'it is HUNTER22.', 'on cad.example.test',
    ]) {
      expect(whatMustNotGo(text, secrets: secrets), isNotNull, reason: text);
    }
    for (final text in ['An outdoor bracket and/or shelf, 60/40 mix, 0.4 mm.', 'Prusament PETG v1.2.3', 'abc', 'Ender-3 V2: strong!', 'black/white', '']) {
      expect(whatMustNotGo(text, secrets: secrets), isNull, reason: text);
    }
  });
}
