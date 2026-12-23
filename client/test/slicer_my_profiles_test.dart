// Printers and filaments of the user's own, as text: what is let in, from a file, from this device and from a saved print, and what is not.
import 'dart:convert';

import 'package:didsa_cad_client/slicer/my_profiles.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/own_profiles.dart';

void main() {
  Map<String, dynamic> fileOf(MyProfile one) => jsonDecode(one.toFile()) as Map<String, dynamic>;
  MyProfile read(Map<String, dynamic> json) => readProfileFile(jsonEncode(json), id: 'my-new');
  Matcher refused([String about = '']) => throwsA(isA<FormatException>().having((e) => e.message, 'message', contains(about)));

  test('a printer and a filament come back out of their files, but for the confirmation', () {
    final printer = ownPrinter(), filament = ownFilament();
    final again = readProfileFile(printer.toFile(), id: 'my-new') as MyPrinter;
    expect(again.toFile(), printer.toFile());
    expect(again.numbers, printer.numbers);
    expect(again.id, 'my-new');
    expect(again.confirmed, isFalse);
    expect((readProfileFile(filament.toFile(), id: 'my-new') as MyFilament).toOrder(), filament.toOrder());
  });

  test('a file has only what it needs: no id of this device, no confirmation, no name of ours for the base', () {
    expect(fileOf(ownPrinter()).keys, unorderedEquals(['didsa_slicer', 'version', 'name', 'base', 'shape', 'zero', ...kMyPrinterRanges.keys]));
    expect(fileOf(ownFilament()).keys, unorderedEquals(['didsa_slicer', 'version', 'name', 'base', 'nozzle_c', 'bed_c']));
  });

  test('the server is never told the name', () {
    expect(jsonEncode([ownPrinter().toOrder(), ownFilament().toOrder()]), isNot(contains('Shed')));
  });

  group('a file that lies', () {
    for (final (what, field, value) in <(String, String, Object?)>[
      ('too hot a nozzle', 'max_nozzle_c', 400),
      ('a little too hot a nozzle', 'max_nozzle_c', 300.01),
      ('too hot a plate', 'max_bed_c', 121),
      ('a number as text', 'max_nozzle_c', '250'),
      ('a yes for a number', 'width_mm', true),
      ('a list for a number', 'width_mm', [300]),
      ('nothing for a number', 'width_mm', null),
      ('a plate of no size', 'width_mm', 0),
      ('below nothing', 'height_mm', -300),
      ('start code', 'start_gcode', 'M104 S400'),
      ('start code under the name of Orca', 'machine_start_gcode', 'M104 S400'),
      ('its own confirmation', 'confirmed', true),
      ('an id of this device', 'id', 'my-other'),
      ('a server', 'server', 'https://example.test'),
      ('another shape', 'shape', 'triangle'),
      ('a base that is a path', 'base', '../../etc/passwd'),
      ('a base that is no text', 'base', {'base': 'tested'}),
      ('an address for a name', 'name', 'see https://example.test'),
      ('a name that turns the text round', 'name', 'Shed\u202egnp'),
      ('two lines for a name', 'name', 'Shed\nM104'),
      ('no name', 'name', '  '),
      ('a very long name', 'name', 'x' * 61),
      ('another version', 'version', 2),
      ('another kind', 'didsa_slicer', 'program'),
    ]) {
      test(what, () => expect(() => read({...fileOf(ownPrinter()), field: value}), refused()));
    }

    test('a number beyond all numbers', () {
      final text = ownPrinter().toFile().replaceFirst('"max_nozzle_c": 260.0', '"max_nozzle_c": 1e999');
      expect(text, contains('1e999'));
      expect(() => readProfileFile(text, id: 'my-new'), refused('nozzle'));
    });

    test('each number just outside its range, and at its ends', () {
      for (final MapEntry(key: name, value: range) in kMyPrinterRanges.entries) {
        // A depth of its own needs a plate that is not round, which this one is not.
        expect(read({...fileOf(ownPrinter()), name: range.low}), isA<MyPrinter>(), reason: name);
        expect(read({...fileOf(ownPrinter()), name: range.high}), isA<MyPrinter>(), reason: name);
        expect(() => read({...fileOf(ownPrinter()), name: range.low - 0.01}), refused(), reason: name);
        expect(() => read({...fileOf(ownPrinter()), name: range.high + 0.01}), refused(), reason: name);
      }
      for (final MapEntry(key: name, value: range) in kMyFilamentRanges.entries) {
        expect(() => read({...fileOf(ownFilament()), name: range.low - 0.01}), refused(), reason: name);
        expect(() => read({...fileOf(ownFilament()), name: range.high + 0.01}), refused(), reason: name);
      }
    });

    test('one number missing', () {
      for (final name in kMyPrinterRanges.keys) {
        expect(() => read({...fileOf(ownPrinter())}..remove(name)), refused('does not say'), reason: name);
      }
    });

    test('a round plate of two sizes, and a filament at odds with itself', () {
      expect(() => read({...fileOf(ownPrinter()), 'shape': 'round', 'width_mm': 200}), refused('round'));
      expect(() => read({...fileOf(ownFilament()), 'nozzle_low_c': 230, 'nozzle_high_c': 200}), refused('lowest'));
      expect(() => read({...fileOf(ownFilament()), 'fan_low_percent': 90, 'fan_percent': 20}), refused('fan'));
      expect(() => read({...fileOf(ownFilament()), 'fan_off_layers': 1.5}), refused('whole'));
    });

    test('something else altogether', () {
      for (final text in ['', 'G28', '[]', '7', '{}', '{"didsa_slicer":', 'x' * (kMostProfileBytes + 1), '{"didsa_slicer":["printer"]}']) {
        expect(() => readProfileFile(text, id: 'my-new'), refused('not a printer or filament file'));
      }
    });
  });

  group('on this device', () {
    Future<SlicerStore> storeWith(String key, List<String> lines) async {
      SharedPreferences.setMockInitialValues({key: lines});
      return SlicerStore()..load();
    }

    test('what was tampered with is never used, nor thrown away', () async {
      final good = ownPrinter(), hot = {...good.toJson(), 'id': 'my-hot', 'max_nozzle_c': 400}, open = {...good.toJson(), 'id': 'my-open', 'confirmed': false};
      final store = await storeWith(SlicerStore.ownPrintersKey, [jsonEncode(hot), jsonEncode(good.toJson()), 'rubbish', jsonEncode(open)]);
      await store.load();
      expect(store.myPrinters.map((p) => p.id), [good.id]);
      await store.keepMine(ownPrinter(id: 'my-two', name: 'Second'));
      expect(store.myPrinters.map((p) => p.name), ['Shed printer', 'Second']);
      expect((await SharedPreferences.getInstance()).getStringList(SlicerStore.ownPrintersKey), hasLength(5));
      await store.dropMine(good);
      expect(store.myPrinters.map((p) => p.id), ['my-two']);
    });

    test('changed, it keeps its place', () async {
      final store = await storeWith(SlicerStore.ownFilamentsKey, []);
      await store.load();
      await store.keepMine(ownFilament());
      await store.keepMine(ownFilament(id: 'my-b', name: 'B'));
      await store.keepMine(ownFilament(name: 'A2'));
      expect(store.myFilaments.map((f) => f.name), ['A2', 'B']);
    });
  });

  test('a printer kept with a print is checked like any other, and goes with its own id only', () {
    final answer = {
      'maker': 'Acme', 'nozzle_mm': 0.4, 'outline': [[0, 0], [300, 0], [300, 300]], 'height_mm': 300, 'max_nozzle_c': 260, 'max_bed_c': 100,
      'qualities': [{'id': 'q', 'name': 'Q', 'layer_height_mm': 0.2}], 'default_quality': 'q',
    };
    final printer = PrinterDetails.ofOwn(ownPrinter(), answer), kept = jsonDecode(jsonEncode(printer.toJson())) as Map<String, dynamic>;
    expect(PrinterDetails.fromJson(kept).sent, ownPrinter().toOrder());
    expect(() => PrinterDetails.fromJson({...kept, 'id': 'tested'}), throwsFormatException);
    final own = kept['own'] as Map<String, dynamic>;
    expect(() => PrinterDetails.fromJson({...kept, 'own': {...own, 'max_nozzle_c': 400}}), throwsFormatException);
    expect(() => PrinterDetails.fromJson({...kept, 'own': {...own, 'confirmed': false}}), throwsFormatException);
    expect(PrinterDetails.fromJson({...kept}..remove('own')).sent, ownPrinter().id, reason: 'an older print has none');
  });
}
