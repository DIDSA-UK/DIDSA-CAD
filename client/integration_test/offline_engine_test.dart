// The offline slicer in the system's own web view, on whatever this runs on, from a part to a file that passed the app's check.
//
//   flutter test integration_test/offline_engine_test.dart -d linux     (or windows, or an Android emulator)
import 'dart:io';
import 'dart:typed_data';

import 'package:didsa_cad_client/slicer/offline/engine_page.dart';
import 'package:didsa_cad_client/slicer/offline/offline_engine.dart';
import 'package:didsa_cad_client/slicer/offline/offline_profiles.dart';
import 'package:didsa_cad_client/slicer/offline/offline_slicer.dart';
import 'package:didsa_cad_client/slicer/slice_runner.dart' show SliceStopped;
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/slicer_offline_shapes.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<OfflineSlice> slice(Uint8List stl, Directory folder, {EngineRun? run, String supports = 'on'}) => OfflineSlicer().slice(
        run ?? EngineRun(),
        printer: offlinePrinter(kOfflineEnder)!,
        filament: kOfflineFilaments.first,
        quality: 'offline-standard',
        settings: {'supports': supports},
        parts: [(stl: File('${folder.path}/part.stl')..writeAsBytesSync(stl), matrix: const [1, 0, 0, 110, 0, 1, 0, 110, 0, 0, 1, 0])],
        folder: folder,
      );

  void say(String what) => print('WEBVIEW ${Platform.operatingSystem}: $what'); // ignore: avoid_print

  testWidgets('slices, twice, and can be stopped', (tester) async {
    await tester.runAsync(() async {
      final folder = Directory.systemTemp.createTempSync('offline');
      // Not on a phone: there the folder of the repository is not there.
      final bracket = File('../backend/tests/data/slicer/bracket.stl');
      final stl = bracket.existsSync() ? bracket.readAsBytesSync() : lip().stl;
      say(bracket.existsSync() ? 'the bracket' : 'an L with a lip');
      for (final supports in ['off', 'on']) {
        final watch = Stopwatch()..start();
        final out = await slice(stl, folder, supports: supports);
        say('supports $supports: ${out.result.layers} layers, ${out.result.grams.toStringAsFixed(1)} g, ${out.result.gcodeBytes} bytes, ${watch.elapsedMilliseconds} ms');
        expect(out.result.layers, 200);
        expect(out.file.readAsStringSync().contains(';TYPE:Support'), supports == 'on');
        if (Platform.environment['DIDSA_KEEP'] case final keep?) out.file.copySync('$keep/app-$supports.gcode');
      }

      late final Stopwatch watch;
      late final EngineRun run;
      run = EngineRun(onProgress: (_) {
        if (run.stopped) return;
        watch = Stopwatch()..start();
        run.stop();
      });
      await expectLater(slice(dome(40, n: 300, rings: 200).stl, folder, run: run), throwsA(isA<SliceStopped>()));
      say('stopped after ${watch.elapsedMilliseconds} ms');
      expect(watch.elapsedMilliseconds, lessThan(2000));
      // And the next one starts as if nothing had happened.
      expect((await slice(box(20, 20, 4).stl, folder)).result.layers, 20);
      folder.deleteSync(recursive: true);
    });
  });

  testWidgets('the page reaches nothing', (tester) async {
    await tester.runAsync(() async {
      // A server on this very device, so that it counts also with no network.
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var asked = 0;
      server.listen((request) {
        asked++;
        request.response
          ..headers.add('Access-Control-Allow-Origin', '*')
          ..write('here')
          ..close();
      });
      final page = systemWebView();
      final said = <String>[];
      final html = await rootBundle.loadString('assets/offline_engine/page.html');
      await page.open(html, said.add);
      Future<void> until(bool Function() done) async {
        for (var i = 0; i < 200 && !done(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(done(), isTrue, reason: '$said');
      }

      await until(() => said.isNotEmpty);
      final address = 'http://127.0.0.1:${server.port}/';
      await page.run("""
        fetch('$address').then(() => DidsaSlicer.postMessage('fetch got through'), () => DidsaSlicer.postMessage('fetch refused'));
        const picture = new Image();
        picture.onload = picture.onerror = () => DidsaSlicer.postMessage('picture tried');
        picture.src = '${address}picture.png';
        const worker = new Worker(URL.createObjectURL(new Blob(["fetch('$address').then(() => postMessage('worker got through'), () => postMessage('worker refused'))"])));
        worker.onmessage = event => DidsaSlicer.postMessage(event.data);
      """);
      await until(() => said.length >= 4);
      say(said.skip(1).join(', '));
      expect(said, containsAll(['fetch refused', 'worker refused']));
      await page.run("location.href = '$address'");
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(asked, 0);
      await page.close();
      await server.close(force: true);
    });
  });
}
