// The rules for the server's extras (`docs/slicer-worker-briefs.md`, "How an app finds the extras"): the pure rules, and what
// `ApiConfig` saves, carries and leaves alone.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/server_extras.dart';
import 'package:didsa_cad_client/storage/server/remote_storage_service.dart';

import 'support/fake_project_store.dart';
import 'support/in_memory_stores.dart';

const _all = {'store': '/store', 'sessions': '/sessions', 'browser': '/browser'};

ServerExtrasHealth _health([Map<String, Object?> more = const {'services': _all}]) =>
    ServerExtrasHealth.parse(jsonEncode({'status': 'ok', ...more}));

String _key(String url, {String own = '', String server = 'https://cad.test'}) =>
    keyForExtra(url: url, ownKey: own, serverUrl: server, serverKey: 'server-key');

Future<void> _prefs([Map<String, Object> values = const {}]) async {
  SharedPreferences.setMockInitialValues(values);
  await ApiConfig.load();
}

Future<void> _connect(String url, String key, [Map<String, Object?> health = const {'services': _all}]) async {
  await ApiConfig.save(baseUrl: url, apiKey: key);
  await ApiConfig.adoptExtras(_health(health));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('what /health said', () {
    test('services gives paths, joined to the server address; the relay and hub as ws / wss', () {
      final health = _health();
      expect(health.listsServices, isTrue);
      expect(health.addressOf(ServerExtra.store, 'https://cad.test'), 'https://cad.test/store');
      expect(health.addressOf(ServerExtra.sessions, 'https://cad.test/'), 'wss://cad.test/sessions');
      expect(health.addressOf(ServerExtra.browser, 'http://pi:8000'), 'ws://pi:8000/browser');
      expect(health.addressOf(ServerExtra.sessions, 'HTTP://pi:8000'), 'ws://pi:8000/sessions');
      expect(health.addressOf(ServerExtra.store, 'https://host.test/didsa/'), 'https://host.test/didsa/store');
    });

    test('the old project_store and session_hub fields are complete addresses and come first', () {
      final health = _health({'services': _all, 'project_store': ' https://store.test/ ', 'session_hub': 'wss://hub.test'});
      expect(health.addressOf(ServerExtra.store, 'https://cad.test'), 'https://store.test');
      expect(health.addressOf(ServerExtra.sessions, 'https://cad.test'), 'wss://hub.test');
      expect(health.addressOf(ServerExtra.browser, 'https://cad.test'), 'wss://cad.test/browser');
    });

    test('a path that is not / plus letters, digits, dashes or underscores is ignored, and so is anything not text', () {
      for (final path in <Object?>[
        'store', '/', '//evil.test', '/a/b', '/store/', '/..', '/store?x=1', '/store#x', '/a b', '@evil.test', 'http://evil.test',
        ':9000', '/%2e%2e', '/store\n', 7, true, null, ['/store'], {'path': '/store'},
      ]) {
        final health = _health({'services': {'store': path}});
        expect(health.addressOf(ServerExtra.store, 'https://cad.test'), isNull, reason: '$path');
        expect(health.listsServices, isTrue);
      }
      expect(_health({'services': {'store': '/a-B_9'}}).addressOf(ServerExtra.store, 'https://cad.test'), 'https://cad.test/a-B_9');
      expect(_health({'project_store': 7, 'session_hub': ['wss://x']}).fullAddresses, isEmpty);
      expect(_health({'project_store': '  '}).fullAddresses, isEmpty);
    });

    test('an older server, a proxy page or odd JSON says nothing', () {
      for (final body in ['', '<html></html>', '[1]', '"ok"', '{"status":"ok"}', '{"services":"store"}', '{"services":["store"]}']) {
        final health = ServerExtrasHealth.parse(body);
        expect(health.listsServices, isFalse, reason: body);
        for (final extra in ServerExtra.values) {
          expect(health.addressOf(extra, 'https://cad.test'), isNull, reason: body);
        }
      }
    });
  });

  group("the server's key", () {
    test("goes only to the server's own scheme, host and port", () {
      expect(_key('https://cad.test/store'), 'server-key');
      expect(_key('wss://cad.test/sessions'), 'server-key');
      expect(_key('https://CAD.test:443/store'), 'server-key');
      expect(_key('ws://pi:8000/browser', server: 'http://pi:8000'), 'server-key');
      expect(_key('http://pi:80/store', server: 'http://pi'), 'server-key');
      expect(_key('ws://pi/sessions', server: 'http://pi:80'), 'server-key');
    });

    test('never to another host, another port, or http against https', () {
      for (final url in [
        'https://other.test/store',
        'https://cad.test.evil.test/store',
        'https://evil.cad.test/store',
        'https://cad.test./store',
        'https://cad.test:8200/store',
        'http://cad.test/store',
        'ws://cad.test/sessions',
        'http://cad.test:443/store',
        // A user name in the address: the host is what follows the @.
        'https://cad.test@evil.test/store',
        'https://cad.test:443@evil.test/store',
        'https://cad.test%40@evil.test/store',
        'ftp://cad.test/store',
        'cad.test/store',
        '//cad.test/store',
        'not an address',
        '',
      ]) {
        expect(_key(url), '', reason: url);
      }
      expect(_key('http://pi:8200', server: 'http://pi:8000'), '');
      expect(_key('https://cad.test/store', server: 'https://cad.test@evil.test'), '');
      expect(_key('https://cad.test/store', server: ''), '');
    });

    test("an extra's own key always wins, wherever it is", () {
      expect(_key('https://cad.test/store', own: 'mine'), 'mine');
      expect(_key('https://other.test', own: ' mine '), 'mine');
    });
  });

  group('the pairing code (rule 7)', () {
    bool inCode(String url, {String own = '', bool found = true}) =>
        extraGoesInCode(url: url, ownKey: own, found: found, serverUrl: 'https://cad.test');

    test('an extra goes in only when typed by hand or elsewhere', () {
      expect(inCode(''), isFalse);
      expect(inCode('https://cad.test/store'), isFalse, reason: 'found on this server: the headset finds it');
      expect(inCode('wss://cad.test/sessions'), isFalse);
      expect(inCode('https://cad.test/store', found: false), isTrue);
      expect(inCode('https://cad.test/store', own: 'typed'), isTrue, reason: 'the headset needs the key');
      expect(inCode('https://store.test'), isTrue);
    });
  });

  group('what ApiConfig saves', () {
    test('a fresh install: everything found is saved, and opened by the server key', () async {
      await _prefs();
      await _connect('https://cad.test', 'server-key');
      expect(ApiConfig.storeUrl, 'https://cad.test/store');
      expect(ApiConfig.hubUrl, 'wss://cad.test/sessions');
      expect(ApiConfig.relayUrl, 'wss://cad.test/browser');
      for (final extra in ServerExtra.values) {
        expect(ApiConfig.ownKeyOf(extra), '');
        expect(ApiConfig.keyOf(extra), 'server-key');
        expect(ApiConfig.isFound(extra), isTrue);
        expect(ApiConfig.isTyped(extra), isFalse);
      }
      expect(ApiConfig.storeConfigured, isTrue);
      // It survives a restart.
      await ApiConfig.load();
      expect(ApiConfig.storeUrl, 'https://cad.test/store');
      expect(ApiConfig.isFound(ServerExtra.store), isTrue);
      expect(ApiConfig.effectiveStoreApiKey, 'server-key');
    });

    test('what is saved wins: a typed address and key are never replaced', () async {
      await _prefs();
      await ApiConfig.saveStore(storeUrl: 'http://pi:8200', storeApiKey: 'store-key');
      await ApiConfig.saveHub(hubUrl: 'wss://hub.test', hubApiKey: '');
      await _connect('https://cad.test', 'server-key');
      expect(ApiConfig.storeUrl, 'http://pi:8200');
      expect(ApiConfig.effectiveStoreApiKey, 'store-key');
      expect(ApiConfig.hubUrl, 'wss://hub.test');
      expect(ApiConfig.keyOf(ServerExtra.sessions), '', reason: "elsewhere: the server's key is not sent");
      expect(ApiConfig.isTyped(ServerExtra.store), isTrue);
      expect(ApiConfig.isTyped(ServerExtra.sessions), isTrue);
      expect(ApiConfig.relayUrl, 'wss://cad.test/browser', reason: 'nothing was saved for it');
    });

    test('a key of its own saved with no address yet is used with the address found', () async {
      await _prefs({'project_store_api_key': 'store-key'});
      await _connect('https://cad.test', 'server-key');
      expect(ApiConfig.effectiveStoreApiKey, 'store-key');
    });

    test('a key typed for a found address counts as typed, and the address stays the found one', () async {
      await _prefs();
      await _connect('https://cad.test', 'server-key');
      await ApiConfig.saveStore(storeUrl: 'https://cad.test/store', storeApiKey: 'store-key');
      expect(ApiConfig.isFound(ServerExtra.store), isTrue);
      expect(ApiConfig.isTyped(ServerExtra.store), isTrue);
      expect(ApiConfig.effectiveStoreApiKey, 'store-key');
    });

    test('an older server, or an extra switched off later, deletes nothing', () async {
      await _prefs();
      await _connect('https://cad.test', 'server-key');
      for (final health in <Map<String, Object?>>[
        {},
        {'services': <String, String>{}},
      ]) {
        await _connect('https://cad.test', 'server-key', health);
        expect(ApiConfig.storeUrl, 'https://cad.test/store');
        expect(ApiConfig.hubUrl, 'wss://cad.test/sessions');
        expect(ApiConfig.relayUrl, 'wss://cad.test/browser');
        expect(ApiConfig.effectiveStoreApiKey, 'server-key');
      }
    });

    test('a new key on the same server is followed: nothing is carried', () async {
      await _prefs();
      await _connect('https://cad.test', 'old-key');
      await _connect('https://cad.test', 'new-key');
      expect(ApiConfig.storeApiKey, '');
      expect(ApiConfig.effectiveStoreApiKey, 'new-key');
    });

    test("moving to another server keeps the found extras working with the old server's key, and never sends them the new one", () async {
      await _prefs();
      await _connect('https://one.test', 'key-one');
      await _connect('https://two.test', 'key-two');
      for (final extra in ServerExtra.values) {
        expect(ApiConfig.urlOf(extra), contains('one.test'));
        expect(ApiConfig.keyOf(extra), 'key-one');
        expect(ApiConfig.isTyped(extra), isFalse, reason: 'it was carried over, not typed');
      }
      // A third server: still the first one's key.
      await _connect('http://127.0.0.1:8000', 'phone-key', {'services': <String, String>{}});
      await ApiConfig.load();
      expect(ApiConfig.effectiveStoreApiKey, 'key-one');
      // Back to the first, whose key has since changed: the extras follow the server's key again.
      await _connect('https://one.test', 'key-one-new');
      for (final extra in ServerExtra.values) {
        expect(ApiConfig.ownKeyOf(extra), '');
        expect(ApiConfig.keyOf(extra), 'key-one-new');
      }
    });

    test('the same server by another scheme or port is another address: the key stays with the old one', () async {
      await _prefs();
      await _connect('http://pi:8000', 'k1');
      await _connect('https://pi:8000', 'k2');
      expect(ApiConfig.storeUrl, 'http://pi:8000/store');
      expect(ApiConfig.effectiveStoreApiKey, 'k1');
    });

    test('a carried key is dropped when the address is changed to another one, not sent there', () async {
      await _prefs();
      await _connect('https://one.test', 'key-one');
      await _connect('https://two.test', 'key-two');
      // The Storage screen sends back the key it showed, with a new address.
      await ApiConfig.saveStore(storeUrl: 'https://third.test', storeApiKey: ApiConfig.storeApiKey);
      await ApiConfig.saveHub(hubUrl: 'wss://third.test', hubApiKey: ApiConfig.hubApiKey);
      await ApiConfig.saveRelay(relayUrl: 'wss://third.test', relayApiKey: ApiConfig.relayApiKey);
      for (final extra in ServerExtra.values) {
        expect(ApiConfig.keyOf(extra), '', reason: extra.name);
      }
      // Changed to the current server's own address, it follows the server's key.
      await ApiConfig.saveStore(storeUrl: 'https://two.test/store', storeApiKey: '');
      expect(ApiConfig.effectiveStoreApiKey, 'key-two');
    });

    test('a carried key saved again unchanged stays; a typed one replaces it', () async {
      await _prefs();
      await _connect('https://one.test', 'key-one');
      await _connect('https://two.test', 'key-two');
      await ApiConfig.saveStore(storeUrl: 'https://one.test/store', storeApiKey: 'key-one');
      expect(ApiConfig.effectiveStoreApiKey, 'key-one');
      expect(ApiConfig.isTyped(ServerExtra.store), isFalse);
      await ApiConfig.saveStore(storeUrl: 'https://one.test/store', storeApiKey: 'typed');
      await _connect('https://one.test', 'key-one');
      expect(ApiConfig.effectiveStoreApiKey, 'typed', reason: 'a typed key is not dropped on coming back');
    });

    test('an existing install with a store on port 8200 and unsent changes is left exactly as it was', () async {
      final store = FakeProjectStore();
      final syncStore = InMemorySyncStore();
      final fileCache = InMemoryFileCache();
      await _prefs({
        'server_url': 'http://pi:8000',
        'api_key': 'cad-key',
        'project_store_url': 'http://pi:8200',
        'project_store_api_key': 'store-key',
      });
      RemoteStorageService service() => RemoteStorageService(httpClient: store.client, syncStore: syncStore, fileCache: fileCache);
      store.createProject('Gearbox');
      final before = service();
      final root = before.rootFor('Gearbox');
      store.offline = true;
      await before.writeFile(root, 'Part.didsa', Uint8List.fromList(utf8.encode('unsent')));
      expect((await syncStore.load(root)).queue, isNotEmpty);

      // A new server, with storage of its own.
      await _connect('https://new.test', 'new-key');

      expect(ApiConfig.storeUrl, 'http://pi:8200');
      expect(ApiConfig.storeApiKey, 'store-key');
      expect(ApiConfig.effectiveStoreApiKey, 'store-key');
      final after = service();
      expect(after.rootFor('Gearbox').persistedKey, root.persistedKey);
      expect((await syncStore.load(root)).queue, isNotEmpty);
      store.offline = false;
      await after.sync(root);
      expect((await syncStore.load(root)).queue, isEmpty);
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'unsent');
    });
  });
}
