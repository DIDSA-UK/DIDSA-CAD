// The offline slicer in the system's own web view, on whatever this runs on, from a part to a file that passed the app's check.
//
//   flutter test integration_test/offline_engine_test.dart -d linux     (or windows, or an Android emulator)
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/slicer/offline/engine_page.dart';
import 'package:didsa_cad_client/slicer/offline/offline_engine.dart' show OfflineEngine;
import 'package:didsa_cad_client/slicer/offline/offline_profiles.dart';
import 'package:didsa_cad_client/slicer/offline/offline_slicer.dart';
import 'package:didsa_cad_client/slicer/slice_runner.dart' show SliceStopped;
import 'package:didsa_cad_client/slicer/slicer_api.dart' show SlicerApiException;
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

  testWidgets('a page that the system ends fails the slice, and not the app', (tester) async {
    await tester.runAsync(() async {
      final folder = Directory.systemTemp.createTempSync('offline');
      final stl = File('${folder.path}/part.stl')..writeAsBytesSync(dome(40, n: 300, rings: 200).stl);
      late HiddenWebView page;
      var ended = false;
      final slicer = OfflineSlicer(engine: OfflineEngine(page: () => page = HiddenWebView()));
      final run = EngineRun(onProgress: (_) {
        if (ended) return;
        ended = true;
        page.view.loadRequest(Uri.parse('chrome://crash')).ignore();
      });
      final ending = slicer.slice(run,
          printer: offlinePrinter(kOfflineEnder)!, filament: kOfflineFilaments.first, quality: 'offline-standard', settings: const {}, parts: [(stl: stl, matrix: const [1, 0, 0, 110, 0, 1, 0, 110, 0, 0, 1, 0])], folder: folder);
      await expectLater(ending, throwsA(isA<SlicerApiException>().having((e) => e.message, 'message', contains('memory'))));
      expect(ended, isTrue);
      say('its page was ended while it sliced');
      expect((await slice(box(20, 20, 4).stl, folder)).result.layers, 20);
      folder.deleteSync(recursive: true);
    });
  }, skip: !Platform.isAndroid);

  // Once as it is. Once more without the block in it that throws away what a script could build a way out with, so that the locks behind it
  // are tried too. On Android the lock does not hold for datagrams, so there WebRTC is only tried the first time.
  for (final bare in [false, true]) {
    testWidgets('the page reaches nothing${bare ? ', with only the locks behind it' : ''}', (tester) async {
      await tester.runAsync(() => _reachesNothing(say, bare: bare));
    });
  }

  testWidgets('what runs in the page ends with it', (tester) async {
    await tester.runAsync(() async {
      final said = <String>[];
      final page = systemWebView();
      await page.open(await rootBundle.loadString('assets/offline_engine/page.html'), said.add);
      Future<void> until(bool Function() done) async {
        for (var i = 0; i < 300 && !done(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(done(), isTrue, reason: '$said');
      }

      await until(() => said.isNotEmpty);
      // In the engine's place: a worker that never rests and one more of its own, as the engine starts them.
      const busy = "const tick = who => { postMessage({ progress: 0, step: who }); setTimeout(tick, 20, who); };"
          "if (self.didsaHelper) tick('helper'); else self.onmessage = ({ data }) => { new Worker(data.helpers).onmessage = event => postMessage(event.data); tick('worker'); };";
      await page.run("didsa.put('engine', '${base64Encode(utf8.encode(busy))}'); didsa.start({})");
      await until(() => said.any((m) => m.contains('helper')) && said.any((m) => m.contains('worker"')));
      // What `close` does first, while the page is still there to tell.
      await page.run('didsa.stop()');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final before = said.length;
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(said.length, before);
      await page.close();
    });
  });
}

/// The same number for connections and for datagrams. Windows keeps some numbers back for the one and not for the other, a hundred in a row.
Future<(ServerSocket, RawDatagramSocket)> _bothOnOnePort() async {
  final any = math.Random();
  for (var tries = 1;; tries++) {
    ServerSocket? server;
    try {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, tries == 1 ? 0 : 20000 + any.nextInt(40000));
      return (server, await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, server.port));
    } on SocketException {
      await server?.close();
      if (tries == 50) rethrow;
    }
  }
}

Future<void> _reachesNothing(void Function(String what) say, {required bool bare}) async {
  // A listener on this very device, so that it counts also with no network. It takes plain connections: one that says nothing counts too.
  final (server, datagrams) = await _bothOnOnePort();
  var trying = 'nothing yet';
  final came = <String>[];
  server.listen((socket) {
    final at = came.length, during = trying;
    came.add('while trying $during: a connection that said nothing');
    socket.listen((bytes) {
      came[at] = 'while trying $during: ${String.fromCharCodes(bytes).replaceAll('\r\n', ' | ')}';
      socket.write('HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nContent-Type: text/html\r\nContent-Length: 4\r\nConnection: close\r\n\r\nhere');
      socket.close().ignore();
    }, onError: (_) {});
    socket.done.ignore();
  });
  datagrams.listen((event) {
    if (event == RawSocketEvent.read) came.add('while trying $trying: a datagram of ${datagrams.receive()?.data.length} bytes');
  });
  // Both are heard, or that nothing came would mean nothing.
  trying = 'the listeners';
  (await Socket.connect(InternetAddress.loopbackIPv4, server.port)).destroy();
  final own = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  own.send(const [1, 2, 3], InternetAddress.loopbackIPv4, server.port);
  for (var i = 0; i < 100 && came.length < 2; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  own.close();
  expect(came, unorderedEquals([contains('a connection'), contains('a datagram of 3 bytes')]));
  came.clear();
  final address = 'http://127.0.0.1:${server.port}';
  final asItIs = await rootBundle.loadString('assets/offline_engine/page.html');
  final html = bare ? asItIs.replaceFirst(RegExp(r'// <nothing-to-build-with>[\s\S]*// </nothing-to-build-with>'), '') : asItIs;
  expect(html != asItIs, bare);

  Future<EnginePage> open(List<String> said) async {
    final page = systemWebView();
    await page.open(html, said.add);
    for (var i = 0; i < 300 && said.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(said, ['{"ready":true,"workers":true}']);
    return page;
  }

  const wait = Duration(milliseconds: 1500);
  // The engine itself is only ever in a worker, so what a worker can do comes first.
  const inWorker = {
    'worker-fetch': "fetch('ADDRESS')",
    'worker-xhr': "const x = new XMLHttpRequest(); x.open('GET', 'ADDRESS'); x.send()",
    'worker-script': "importScripts('ADDRESS')",
    'worker-socket': "new WebSocket('ADDRESS'.replace('http', 'ws'))",
    'worker-events': "new EventSource('ADDRESS')",
    'worker-worker': "new Worker('ADDRESS')",
    'worker-module': "import('ADDRESS')",
  };
  final inPage = {
    'fetch': "fetch('ADDRESS').catch(() => {})",
    'beacon': "navigator.sendBeacon('ADDRESS', 'x')",
    'picture': "new Image().src = 'ADDRESS'",
    'style': "document.head.append(Object.assign(document.createElement('link'), {rel: 'stylesheet', href: 'ADDRESS'}))",
    'prefetch': "document.head.append(Object.assign(document.createElement('link'), {rel: 'prefetch', href: 'ADDRESS'}))",
    'preconnect': "document.head.append(Object.assign(document.createElement('link'), {rel: 'preconnect', href: 'ADDRESS'}))",
    'icon': "document.head.append(Object.assign(document.createElement('link'), {rel: 'icon', href: 'ADDRESS'}))",
    'script': "document.head.append(Object.assign(document.createElement('script'), {src: 'ADDRESS'}))",
    'frame': "document.documentElement.append(Object.assign(document.createElement('iframe'), {src: 'ADDRESS'}))",
    if (!(bare && Platform.isAndroid)) 'webrtc': "const c = new RTCPeerConnection({iceServers: [{urls: 'stun:127.0.0.1:PORT'}]}); c.createDataChannel('x'); c.createOffer().then(o => c.setLocalDescription(o))",
    if (!(bare && Platform.isAndroid)) 'webrtc-frame':
          "const f = document.createElement('iframe'); document.documentElement.append(f); const c = new f.contentWindow.RTCPeerConnection({iceServers: [{urls: 'stun:127.0.0.1:PORT'}]}); c.createDataChannel('x'); c.createOffer().then(o => c.setLocalDescription(o))",
    'window': "window.open('ADDRESS')",
    // These leave the page, if they work, so each has one of its own.
    'form': "const f = document.createElement('form'); f.method = 'POST'; f.action = 'ADDRESS'; document.documentElement.append(f); f.submit()",
    'refresh': "document.head.append(Object.assign(document.createElement('meta'), {httpEquiv: 'refresh', content: '0;url=ADDRESS'}))",
    'link': "const a = document.createElement('a'); a.href = 'ADDRESS'; document.documentElement.append(a); a.click()",
    'location': "location.href = 'ADDRESS'",
  };
  var said = <String>[];
  var page = await open(said);
  trying = 'opening the page';
  await Future<void>.delayed(wait);
  for (final MapEntry(key: name, value: script) in {...inWorker, ...inPage}.entries) {
    if (name == 'worker-fetch' || const {'form', 'refresh', 'link', 'location'}.contains(name)) {
      await page.close();
      said = [];
      page = await open(said);
    }
    trying = name;
    final code = script.replaceAll('ADDRESS', '$address/$name?secret').replaceAll('PORT', '${server.port}');
    await page.run(inWorker.containsKey(name)
        ? "{ const worker = new Worker(URL.createObjectURL(new Blob([${jsonEncode(code)}]))); worker.onerror = event => event.preventDefault(); }"
        : 'try { (() => { $code })() } catch {}');
    await Future<void>.delayed(wait);
  }
  trying = 'closing the page';
  await page.close();
  await Future<void>.delayed(wait);
  say(came.isEmpty ? 'nothing got out in ${inWorker.length + inPage.length} ways${bare ? ', with only the locks behind the page' : ''}' : 'GOT OUT\n${came.join('\n')}');
  expect(came, isEmpty);
  datagrams.close();
  await server.close();
}
