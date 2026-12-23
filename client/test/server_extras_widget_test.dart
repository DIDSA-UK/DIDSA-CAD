// The screens of "one server" (brief H1): the Server screen's line for each extra, Storage's Advanced, and what the pairing code
// carries before and after. The rules themselves are `server_extras_test.dart`.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/home/home_screen.dart';
import 'package:didsa_cad_client/home/home_theme.dart';
import 'package:didsa_cad_client/home/server_screen.dart';
import 'package:didsa_cad_client/home/storage_screen.dart';
import 'package:didsa_cad_client/vr_pairing/headset_pairing.dart';
import 'package:didsa_cad_client/vr_pairing/headset_pairing_screen.dart';

const _cad = 'https://cad.test';
const _phone = Size(400, 850);
const _desktop = Size(1400, 900);

/// A server behind its front door at [_cad]: `/health` with `services`, each extra's `/health` wanting its key, and the OpenAPI list the
/// pairing checks read. Anything else answers as a plain reachable server.
class _Server {
  Map<String, String>? services = {'store': '/store', 'sessions': '/sessions', 'browser': '/browser'};
  Map<String, String> more = {};
  String key = 'server-key';
  String storeKey = 'server-key';
  String hubKey = 'server-key';
  bool storeDown = false;
  final List<http.Request> requests = [];

  late final MockClient client = MockClient((request) async {
    requests.add(request);
    final path = request.url.path;
    final sent = request.headers['X-API-Key'];
    if (path == '/store/health') {
      if (storeDown) return http.Response('bad gateway', 502);
      return sent == storeKey ? http.Response('{"status":"ok","api_features":[]}', 200) : http.Response('{}', 401);
    }
    if (path == '/sessions/health') return sent == hubKey ? http.Response('{}', 200) : http.Response('{}', 401);
    if (path == '/openapi.json') {
      return http.Response(jsonEncode({'paths': {for (final p in HeadsetPairing.requiredPaths) p: {}, for (final p in HeadsetPairing.optionalPaths.keys) p: {}}}), 200);
    }
    // Services of their own, on other hosts or ports.
    if (request.url.host != 'cad.test' || request.url.port != 443) return http.Response('{}', 200);
    if (sent != key) return http.Response('{}', 401);
    return http.Response(jsonEncode({'status': 'ok', if (services != null) 'services': services, ...more}), 200);
  });

  /// Every key sent anywhere but the server itself.
  Iterable<String> keysSentElsewhere() =>
      [
        for (final r in requests)
          if ((r.url.host != 'cad.test' || r.url.port != 443) && r.headers['X-API-Key'] != null) r.headers['X-API-Key']!,
      ];
}

Future<void> _prefs([Map<String, Object> values = const {}]) async {
  SharedPreferences.setMockInitialValues({'home_style': HomeStyle.blueprint.name, ...values});
  await ApiConfig.load();
  await HomePreferences.load();
}

Map<String, Object> _connected([Map<String, Object> more = const {}]) => {'server_url': _cad, 'api_key': 'server-key', ...more};

/// What a server's found extras leave in the settings.
Map<String, Object> _found() => _connected({
      for (final (pref, url) in [
        ('project_store_url', '$_cad/store'),
        ('session_hub_url', 'wss://cad.test/sessions'),
        ('browser_relay_url', 'wss://cad.test/browser'),
      ]) ...{pref: url, '${pref}_found': url},
    });

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _show(WidgetTester tester, Widget screen, {Size size = _phone}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(MaterialApp(home: screen));
  await _settle(tester);
}

Future<void> _connect(WidgetTester tester, {String url = _cad, String key = 'server-key'}) async {
  await tester.enterText(find.byKey(const ValueKey('server-url-field')), url);
  await tester.enterText(find.byKey(const ValueKey('server-key-field')), key);
  await tester.pump();
  await tester.tap(find.byKey(const ValueKey('server-connect')));
  await _settle(tester);
}

String _line(WidgetTester tester, String extra) => tester.widget<Text>(find.byKey(ValueKey('server-extra-$extra'))).data!;

Future<Map<String, String>> _code(WidgetTester tester, _Server server) async {
  await tester.pumpWidget(MaterialApp(home: HeadsetPairingScreen(key: UniqueKey(), httpClient: server.client)));
  await _settle(tester);
  final text = tester.widget<MetaData>(find.byKey(const ValueKey('headset-pairing-payload'))).metaData as String;
  return Uri.splitQueryString(text.substring(text.indexOf('?') + 1));
}

void main() {
  for (final (layout, size) in [('phone', _phone), ('desktop', _desktop)]) {
    group('$layout layout', () {
      testWidgets('a fresh app reaches storage with one address and one key', (tester) async {
        await _prefs();
        final server = _Server();
        await _show(tester, HomeScreen(httpClient: server.client), size: size);
        await tester.tap(find.byKey(const ValueKey('tile-server')));
        await _settle(tester);
        await _connect(tester);

        expect(_line(tester, 'store'), 'Storage: on');
        expect(_line(tester, 'sessions'), 'Live sessions: on');
        expect(_line(tester, 'browser'), 'VR browser: on');
        expect(ApiConfig.storeUrl, '$_cad/store');
        expect(ApiConfig.storeConfigured, isTrue);
        await tester.ensureVisible(find.byKey(const ValueKey('server-done')));
        await tester.tap(find.byKey(const ValueKey('server-done')));
        await _settle(tester);
        expect(find.byType(ServerScreen), findsNothing);
        expect(tester.widget<StatusLight>(find.byKey(const ValueKey('light-storage'))).color, HomeTheme.blueprint.ok);
        expect(server.keysSentElsewhere(), isEmpty);
      });

      testWidgets('Storage: found needs no typing, and Advanced is shut; typed, it is open', (tester) async {
        await _prefs(_found());
        await _show(tester, StorageScreen(httpClient: _Server().client), size: size);
        expect(find.text('Found on your server: $_cad/store'), findsOneWidget);
        expect(find.byKey(const ValueKey('store-url-field')), findsNothing);
        await tester.ensureVisible(find.text('Advanced'));
        await tester.tap(find.text('Advanced'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('store-url-field')), findsOneWidget);

        await _prefs(_connected({'project_store_url': 'http://pi:8200', 'project_store_api_key': 'store-key'}));
        await tester.pumpWidget(const SizedBox());
        await _show(tester, StorageScreen(httpClient: _Server().client), size: size);
        expect(find.byKey(const ValueKey('store-url-field')), findsOneWidget);
        expect(find.byKey(const ValueKey('store-status')), findsNothing);
      });

      testWidgets('the pairing code: found extras are left to the headset, typed ones are in it', (tester) async {
        await _prefs(_found());
        await tester.binding.setSurfaceSize(Size(size.width, 2000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final server = _Server();
        final found = await _code(tester, server);
        expect(found.keys.toSet(), {'n', 'u', 'k'});
        expect(find.byKey(const ValueKey('headset-pairing-store-note')), findsNothing);
        expect(find.byKey(const ValueKey('headset-pairing-hub-note')), findsNothing);
        expect(find.byKey(const ValueKey('headset-pairing-hub-url')), findsNothing, reason: 'Advanced is shut');
        await tester.tap(find.text('Advanced'));
        await tester.pumpAndSettle();
        expect(find.textContaining('the headset finds it by itself, so it is not in the code'), findsNWidgets(2));

        // An install from before: typed addresses with keys of their own.
        await _prefs(_connected({
          'project_store_url': 'https://cad.test:8200',
          'project_store_api_key': 'pk',
          'session_hub_url': 'wss://cad.test:8300',
          'session_hub_api_key': 'hk',
          'browser_relay_url': 'wss://cad.test:8100',
          'browser_relay_api_key': 'rk',
        }));
        final typed = await _code(tester, server);
        expect(typed['p'], 'https://cad.test:8200');
        expect(typed['pk'], 'pk');
        expect(typed['h'], 'wss://cad.test:8300');
        expect(typed['hk'], 'hk');
        expect(typed['r'], 'wss://cad.test:8100');
        expect(typed['rk'], 'rk');
        expect(find.byKey(const ValueKey('headset-pairing-hub-url')), findsOneWidget, reason: 'typed: Advanced is open');
      });
    });
  }

  group('the Server screen', () {
    testWidgets('an extra that is off says so, and nothing is saved for it', (tester) async {
      await _prefs();
      await _show(tester, ServerScreen(httpClient: (_Server()..services = {'store': '/store'}).client));
      await _connect(tester);
      expect(_line(tester, 'sessions'), 'Live sessions: off on this server');
      expect(_line(tester, 'browser'), 'VR browser: off on this server');
      expect(ApiConfig.hubUrl, '');
      expect(ApiConfig.relayUrl, '');
    });

    testWidgets('an older server: no lines, straight back as before', (tester) async {
      await _prefs();
      await _show(
        tester,
        Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ServerScreen(httpClient: (_Server()..services = null).client))),
            child: const Text('open'),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await _settle(tester);
      await _connect(tester);
      expect(find.byType(ServerScreen), findsNothing);
      expect(ApiConfig.storeUrl, '');
    });

    testWidgets('an extra with a key of its own is said, with where to type it', (tester) async {
      await _prefs();
      await _show(tester, ServerScreen(httpClient: (_Server()..storeKey = 'other'..hubKey = 'another').client));
      await _connect(tester);
      expect(_line(tester, 'store'), 'Storage: on, but it has a key of its own: type it under Storage > Advanced');
      expect(_line(tester, 'sessions'), contains('type it under Connect a VR headset > Advanced'));
    });

    testWidgets('an extra that does not answer says so, and its address is kept', (tester) async {
      await _prefs();
      await _show(tester, ServerScreen(httpClient: (_Server()..storeDown = true).client));
      await _connect(tester);
      expect(_line(tester, 'store'), 'Storage: on, but not answering just now');
      expect(ApiConfig.storeUrl, '$_cad/store');
    });

    testWidgets('an address already saved is kept, said, and never sent the server key', (tester) async {
      await _prefs({'project_store_url': 'http://pi:8200', 'project_store_api_key': ''});
      final server = _Server();
      await _show(tester, ServerScreen(httpClient: server.client));
      await _connect(tester);
      expect(_line(tester, 'store'), 'Storage: on. This app keeps using http://pi:8200');
      expect(ApiConfig.storeUrl, 'http://pi:8200');
      expect(ApiConfig.storeConfigured, isFalse);
      expect(server.keysSentElsewhere(), isEmpty);

      server.services = {};
      await tester.tap(find.byKey(const ValueKey('server-connect')));
      await _settle(tester);
      expect(_line(tester, 'store'), 'Storage: off on this server. This app still uses http://pi:8200');
    });

    testWidgets("a complete address elsewhere in project_store is saved but never sent the server's key", (tester) async {
      await _prefs();
      final server = _Server()..more = {'project_store': 'https://store.elsewhere.test'};
      await _show(tester, ServerScreen(httpClient: server.client));
      await _connect(tester);
      expect(ApiConfig.storeUrl, 'https://store.elsewhere.test');
      expect(_line(tester, 'store'), 'Storage: on, at another address, so it needs its own key: type it under Storage > Advanced');
      expect(server.keysSentElsewhere(), isEmpty);
    });

    testWidgets('the lines go when the address or key is edited', (tester) async {
      await _prefs();
      await _show(tester, ServerScreen(httpClient: _Server().client));
      await _connect(tester);
      expect(find.byKey(const ValueKey('server-connected')), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('server-url-field')), 'https://another.test');
      await tester.pump();
      expect(find.byKey(const ValueKey('server-connected')), findsNothing);
    });
  });

  group('Storage and pairing', () {
    testWidgets("an address that is not the server's, saved with no key: nothing is sent there", (tester) async {
      await _prefs(_connected());
      final server = _Server();
      await _show(tester, StorageScreen(httpClient: server.client), size: const Size(500, 1600));
      await tester.tap(find.text('Advanced'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('store-url-field')), 'https://store.elsewhere.test');
      await tester.tap(find.byKey(const ValueKey('store-save-button')));
      await _settle(tester);
      expect(find.textContaining("the server's key is not sent there"), findsOneWidget);
      expect(server.requests, isEmpty);
    });

    testWidgets("the server's own storage saved with no key is checked with the server key", (tester) async {
      await _prefs(_connected());
      final server = _Server();
      await _show(tester, StorageScreen(httpClient: server.client), size: const Size(500, 1600));
      await tester.tap(find.text('Advanced'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('store-url-field')), '$_cad/store/');
      await tester.tap(find.byKey(const ValueKey('store-save-button')));
      await _settle(tester);
      expect(find.text('Saved. Cloud storage answered.'), findsOneWidget);
      expect(server.requests.single.headers['X-API-Key'], 'server-key');
      expect(ApiConfig.storeApiKey, '', reason: "the server's key is not copied into the storage key");
    });

    testWidgets('a key typed for a found storage puts it in the code', (tester) async {
      await _prefs({..._found(), 'project_store_api_key': 'typed'});
      await tester.binding.setSurfaceSize(const Size(500, 2000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final code = await _code(tester, _Server());
      expect(code['p'], '$_cad/store');
      expect(code['pk'], 'typed');
      expect(code.containsKey('h'), isFalse);
    });

    testWidgets('extras found on a server used before are in the code, and said to be from it', (tester) async {
      await _prefs(_found());
      await ApiConfig.save(baseUrl: 'https://new.test', apiKey: 'new-key');
      final server = _Server();
      await tester.binding.setSurfaceSize(const Size(500, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: HeadsetPairingScreen(baseUrl: _cad.replaceFirst('cad', 'new'), apiKey: 'new-key', httpClient: MockClient((request) async {
        if (request.url.path == '/openapi.json') return server.client.get(request.url);
        return http.Response('{}', 200);
      }))));
      await _settle(tester);
      final text = tester.widget<MetaData>(find.byKey(const ValueKey('headset-pairing-payload'))).metaData as String;
      final code = Uri.splitQueryString(text.substring(text.indexOf('?') + 1));
      expect(code['k'], 'new-key');
      expect(code['pk'], 'server-key', reason: "the old server's key, for the old server's storage");
      expect(code['p'], '$_cad/store');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('headset-pairing-previous-server-note'))).data,
        contains('the key of a server you used before, for $_cad/store, wss://cad.test/sessions'),
      );
      await tester.tap(find.text('Advanced'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Found on a server you used before'), findsNWidgets(2));
    });

    testWidgets('a found hub with a key of its own is said on the pairing screen, and no note about a previous server', (tester) async {
      await _prefs(_found());
      await tester.binding.setSurfaceSize(const Size(500, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final code = await _code(tester, _Server()..hubKey = 'other');
      expect(code.containsKey('hk'), isFalse);
      expect(find.textContaining('it has a key of its own (SESSION_HUB_API_KEY)'), findsOneWidget);
      expect(find.byKey(const ValueKey('headset-pairing-previous-server-note')), findsNothing);
    });
  });
}
