// Moving to another address of the same store (`docs/one-server-scope.md` section 5): nothing on the device may be lost, sent twice, or sent
// to another store. The real sync store and file cache on disk, fake stores behind addresses, and settings that can be cut off between any
// two writes. The settings go through the plugin's channel here, so this file never calls `SharedPreferences.setMockInitialValues`.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/server_extras.dart';
import 'package:didsa_cad_client/storage/file_cache.dart';
import 'package:didsa_cad_client/storage/project_root.dart';
import 'package:didsa_cad_client/storage/server/remote_storage_service.dart';
import 'package:didsa_cad_client/storage/server/store_mover.dart';
import 'package:didsa_cad_client/storage/server/sync_conflicts.dart';
import 'package:didsa_cad_client/storage/server/sync_state.dart';
import 'package:didsa_cad_client/storage/storage_service.dart';

import 'support/fake_project_store.dart';
import 'support/fake_store_network.dart';

const _old = 'http://pi:8200';
const _new = 'http://pi:8000/store';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// What is saved on the device, and a switch that cuts the app off after some more writes.
class _Disk {
  final Map<String, Object> values = {};
  int? writesLeft;
  int writes = 0;

  Future<Object?> handle(MethodCall call) async {
    if (call.method.startsWith('getAll')) return Map<String, Object>.of(values);
    final arguments = (call.arguments as Map).cast<String, Object?>();
    if (writesLeft == 0) throw PlatformException(code: 'killed');
    if (writesLeft != null) writesLeft = writesLeft! - 1;
    writes++;
    final key = arguments['key']! as String;
    call.method == 'remove' ? values.remove(key) : values[key] = arguments['value']!;
    return true;
  }

  String? operator [](String key) => values['flutter.$key'] as String?;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late _Disk disk;
  late FakeStoreNetwork net;
  late FakeProjectStore store;
  late StoreMover mover;

  RemoteStorageService newApp({int chunk = kChunkThresholdBytes}) => RemoteStorageService(
        httpClient: net.client,
        syncStore: SyncStore(directory: Directory('${temp.path}/sync')),
        fileCache: FileCache(cacheDirectory: Directory('${temp.path}/cache')),
        treeTtl: Duration.zero,
        chunkThresholdBytes: chunk,
        chunkBytes: 10,
      );

  /// The app is started again: only what reached the disk is left.
  Future<void> restart() async {
    disk.writesLeft = null;
    await (await SharedPreferences.getInstance()).reload();
    await ApiConfig.load();
  }

  Future<void> install(Map<String, String> settings) async {
    disk.values
      ..clear()
      ..addAll({for (final e in settings.entries) 'flutter.${e.key}': e.value});
    await restart();
  }

  Future<void> moveTo(String address, {bool? answer}) async {
    final check = await mover.checkMove(address);
    expect(check, isA<MoveAllowed>(), reason: check is MoveRefused ? check.message : null);
    expect((check as MoveAllowed).question, answer == null ? isNull : isNotNull);
    if (answer != false) await mover.move(check);
  }

  Future<String> refusal(String address) async {
    final check = await mover.checkMove(address);
    expect(check, isA<MoveRefused>());
    return (check as MoveRefused).message;
  }

  /// What "Save and check" does with an address and key typed under Advanced.
  Future<TypedAddress?> type(String address, {String key = 'store-key', bool? answer}) async {
    TypedAddress? typed;
    if (StoreMover.needsCheck(address)) {
      typed = await mover.checkTyped(address, ApiConfig.keyFor(url: address, ownKey: key));
      expect(typed.question, answer == null ? isNull : isNotNull);
    }
    await StoreMover.saveTyped(address, key, typed, same: answer ?? true);
    return typed;
  }

  Future<String> read(RemoteStorageService app, ServerProjectRoot root, String path) async =>
      utf8.decode(await app.readFile((await app.resolve(root, path))!));

  Future<void> writeOffline(RemoteStorageService app, ServerProjectRoot root, String path, String text) async {
    net.down.addAll([_old, _new]);
    await app.writeFile(root, path, _bytes(text));
    net.down.clear();
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('didsa_store_move_test_');
    disk = _Disk();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/shared_preferences'), disk.handle);
    store = FakeProjectStore();
    net = FakeStoreNetwork()
      ..stores[_old] = store
      ..stores[_new] = store;
    store.createProject('Gearbox');
    mover = StoreMover(httpClient: net.client, syncStore: SyncStore(directory: Directory('${temp.path}/sync')));
    await install({'server_url': 'http://pi:8000', 'api_key': 'server-key', 'project_store_url': _old, 'project_store_api_key': 'store-key'});
  });

  tearDown(() => temp.delete(recursive: true));

  /// Everything a device can hold for a project: a copy read, a kept "mine", a clash, a save not sent, and a large upload cut off half way.
  Future<({RemoteStorageService app, ServerProjectRoot root, Uint8List big})> busyDevice() async {
    for (final path in ['Read.didsa', 'Mine.didsa', 'Clash.didsa', 'Edit.didsa']) {
      store.write('Gearbox', path, _bytes('$path v1'));
    }
    final app = newApp(chunk: 40);
    final root = app.rootFor('Gearbox');
    app.beginSession(root);
    for (final path in ['Read.didsa', 'Mine.didsa', 'Clash.didsa', 'Edit.didsa']) {
      await read(app, root, path);
    }
    // Mine: theirs taken, mine kept. Then a clash that nobody settled.
    for (final path in ['Mine.didsa', 'Clash.didsa']) {
      store.write('Gearbox', path, _bytes('$path theirs'));
      await expectLater(app.writeFile(root, path, _bytes('$path mine')), throwsA(isA<SyncConflictException>()));
    }
    await app.resolveConflicts(root, {'Mine.didsa': ConflictChoice.takeTheirs});
    final big = Uint8List.fromList(List.generate(55, (i) => i));
    store.dieAfter = 4;
    await app.writeFile(root, 'Big.didsa', big);
    store.restart();
    await writeOffline(app, root, 'Edit.didsa', 'Edit.didsa v2');
    expect(store.chunksReceived, inInclusiveRange(1, 5));
    return (app: app, root: root, big: big);
  }

  Future<String> held(RemoteStorageService app, ServerProjectRoot root) async {
    final state = await SyncStore(directory: Directory('${temp.path}/sync')).load(root);
    return jsonEncode({
      'state': state.toJson(),
      'queued': {for (final path in state.queue.keys) path: await SyncStore(directory: Directory('${temp.path}/sync')).getQueued(root, path)},
      'mine': await app.keptCopy(root, 'Mine.didsa'),
      'cached': (await FileCache(cacheDirectory: Directory('${temp.path}/cache')).get(root, 'Read.didsa'))?.bytes,
    });
  }

  /// Settles the clash, syncs, and checks that every change arrived exactly once.
  Future<void> sendsEverythingOnce(RemoteStorageService app, ServerProjectRoot root, Uint8List big) async {
    expect((await app.conflicts(root)).map((c) => c.path), ['Clash.didsa']);
    expect(utf8.decode((await app.keptCopy(root, 'Mine.didsa'))!), 'Mine.didsa mine');
    await app.resolveConflicts(root, {'Clash.didsa': ConflictChoice.keepMine});
    final report = await app.sync(root);
    expect((report.error, report.conflicts.length), (null, 0));
    expect(report.sent, unorderedEquals(['Clash.didsa', 'Edit.didsa', 'Big.didsa']));
    await app.sync(root);
    expect(utf8.decode(store.bytesOf('Gearbox', 'Clash.didsa')!), 'Clash.didsa mine');
    expect(utf8.decode(store.bytesOf('Gearbox', 'Edit.didsa')!), 'Edit.didsa v2');
    expect(store.bytesOf('Gearbox', 'Big.didsa'), big);
    expect([for (final path in ['Clash.didsa', 'Edit.didsa', 'Big.didsa']) store.historyLength('Gearbox', path)], [3, 2, 1]);
    expect(store.count('POST /projects/Gearbox/uploads/sessions'), 1, reason: 'the large upload went on where it was');
    expect(store.chunksReceived, 6);
  }

  group('the move', () {
    test('with the project open: everything held is as it was, and is sent once, to the new address', () async {
      final (:app, :root, :big) = await busyDevice();
      final before = await held(app, root);

      expect(await mover.offer(), _new);
      expect(net.keysSentTo(_new), isEmpty, reason: 'the storage key goes there only once the button is pressed');
      await moveTo(_new);

      expect(ApiConfig.storeUrl, _new);
      expect(ApiConfig.storeName, _old);
      expect(app.rootFor('Gearbox'), root);
      expect(await held(app, root), before);
      net.requests.clear();
      net.down.add(_old); // the old port may be closed from now on
      await sendsEverythingOnce(app, root, big);
      expect(net.requests.map((r) => (r.address, r.key)).toSet(), {(_new, 'store-key')});
      expect(await mover.offer(), isNull);
    });

    test('and after a restart', () async {
      final (:app, :root, :big) = await busyDevice();
      final before = await held(app, root);
      await moveTo(_new);
      await restart();
      final again = newApp(chunk: 40);
      expect((ApiConfig.storeUrl, ApiConfig.isFound(ServerExtra.store)), (_new, true));
      expect(again.rootFor('Gearbox').persistedKey, root.persistedKey);
      expect(await held(again, root), before);
      await sendsEverythingOnce(again, root, big);
    });

    for (var killAfter = 0; killAfter < 5; killAfter++) {
      test('cut off after $killAfter writes of the settings: nothing is lost, and it can be finished', () async {
        final (:app, :root, :big) = await busyDevice();
        final before = await held(app, root);
        final check = await mover.checkMove(_new) as MoveAllowed;
        disk
          ..writes = 0
          ..writesLeft = killAfter;
        var killed = false;
        try {
          await mover.move(check);
        } on PlatformException {
          killed = true;
        }
        expect(killed, killAfter < 3, reason: 'a move is three writes: the name, the found note, the address');
        await restart();

        expect(ApiConfig.storeUrl, killed ? _old : _new);
        expect(ApiConfig.storeName, _old);
        expect(ApiConfig.effectiveStoreApiKey, 'store-key');
        final again = newApp(chunk: 40);
        expect(again.rootFor('Gearbox').persistedKey, root.persistedKey);
        expect(await held(again, root), before);
        if (killed) await moveTo(_new);
        await sendsEverythingOnce(again, root, big);
      });
    }

    test('cut off at every write of an address typed by hand', () async {
      for (var killAfter = 0; killAfter < 4; killAfter++) {
        await install({'server_url': 'http://pi:8000', 'api_key': 'server-key', 'project_store_url': _old, 'project_store_api_key': 'store-key'});
        final typed = await mover.checkTyped(_new, 'store-key');
        disk.writesLeft = killAfter;
        try {
          await StoreMover.saveTyped(_new, 'store-key', typed);
        } on PlatformException {
          // Cut off.
        }
        await restart();
        expect(ApiConfig.storeName, _old, reason: 'after $killAfter writes, at ${ApiConfig.storeUrl}');
      }
      expect(ApiConfig.storeUrl, _new);
    });

    test('a second project on the same store moves with it', () async {
      store.createProject('Bracket');
      final app = newApp();
      for (final project in ['Gearbox', 'Bracket']) {
        await writeOffline(app, app.rootFor(project), 'Part.didsa', project);
      }
      await moveTo(_new);
      for (final project in ['Gearbox', 'Bracket']) {
        await app.sync(app.rootFor(project));
        expect(utf8.decode(store.bytesOf(project, 'Part.didsa')!), project);
        expect(store.historyLength(project, 'Part.didsa'), 1);
      }
    });

    test('a store with no key of its own: the server key opens the new address, and never went to the old one', () async {
      store = FakeProjectStore(apiKey: 'server-key');
      net.stores
        ..[_old] = store
        ..[_new] = store;
      // The key typed for the old address is cleared, so only the ID remembered from before speaks for it.
      await ApiConfig.rememberStoreId(_old, store.storeId!);
      await type(_old, key: '');
      await moveTo(_new, answer: true);
      expect(net.keysSentTo(_old), isEmpty);
      expect((ApiConfig.effectiveStoreApiKey, ApiConfig.storeName), ('server-key', _old));
    });

    test('a storage key the new address refuses: refused, with what to do', () async {
      final other = FakeProjectStore(apiKey: 'server-key');
      net.stores[_new] = other;
      expect(await refusal(_new), allOf(contains('nothing was changed'), contains('clear the key under Advanced')));
      expect(ApiConfig.storeUrl, _old);
    });
  });

  group('not the same store', () {
    test('a copied store: same ID, another run', () async {
      net.stores[_new] = FakeProjectStore()..storeId = store.storeId;
      expect(await mover.offer(), _new);
      expect(await refusal(_new), contains('is a copy of the one at $_old'));
      expect((ApiConfig.storeUrl, disk['project_store_url']), (_old, _old));
    });

    test('another store, also one with a project of the same name: each keeps its own', () async {
      final other = net.stores[_new] = FakeProjectStore()..createProject('Gearbox');
      final app = newApp();
      final root = app.rootFor('Gearbox');
      await writeOffline(app, root, 'Part.didsa', 'for the old store');
      expect(await refusal(_new), contains('is another one'));

      await type(_new);
      expect(ApiConfig.storeName, _new, reason: 'typed by hand it is used, as a store of its own');
      final otherRoot = app.rootFor('Gearbox');
      expect(otherRoot, isNot(root));
      await writeOffline(app, otherRoot, 'Part.didsa', 'for the new store');
      await app.sync(otherRoot);
      await expectLater(app.sync(root), throwsA(isA<StorageException>()), reason: 'the old store is not the one in use');
      expect(utf8.decode(other.bytesOf('Gearbox', 'Part.didsa')!), 'for the new store');
      expect(store.livePaths('Gearbox'), isEmpty);

      await type(_old);
      await app.sync(root);
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'for the old store');
      expect(other.historyLength('Gearbox', 'Part.didsa'), 1);
    });

    test('started again between the two answers is not taken for a copy', () async {
      var asked = false;
      net.intercept = (address, path) {
        if (address != _new || asked) return null;
        asked = true;
        return http.Response(jsonEncode({'store_id': store.storeId, 'instance': 'the-run-before'}), 200);
      };
      await moveTo(_new);
      expect(asked, isTrue);
    });

    test('an older store, with no ID: not offered, and refused', () async {
      store.storeId = null;
      expect(await mover.offer(), isNull);
      expect(await refusal(_new), contains('too old to say which one it is'));
    });

    test('an older server, no server, no storage, or already there: nothing offered', () async {
      net.services = null;
      expect(await mover.offer(), isNull);
      net.services = {'store': 'http://elsewhere/store'};
      expect(await mover.offer(), isNull);
      net.services = {'store': '/store'};
      net.down.add('http://pi:8000');
      expect(await mover.offer(), isNull);
      net.down.clear();
      await type('');
      expect(await mover.offer(), isNull);
      await type(_new);
      expect(await mover.offer(), isNull);
      expect(net.requests.where((r) => r.address == _new && r.key == 'server-key'), isEmpty);
    });
  });

  group('something does not answer', () {
    test('the new address: refused, nothing changed', () async {
      net.down.add(_new);
      expect(await refusal(_new), contains('did not answer'));
      expect(ApiConfig.storeUrl, _old);
    });

    test('the old address, with the ID it had: only after asking', () async {
      await mover.offer(); // the ID is learnt by using the store
      final app = newApp();
      final root = app.rootFor('Gearbox');
      await writeOffline(app, root, 'Part.didsa', 'unsent');
      net.down.add(_old);
      expect(await mover.offer(), _new);
      await moveTo(_new, answer: false);
      expect(ApiConfig.storeUrl, _old);
      await moveTo(_new, answer: true);
      await app.sync(root);
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'unsent');
    });

    test('the old address, whose ID was never learnt, or was another', () async {
      net.down.add(_old);
      expect(await mover.offer(), isNull);
      expect(await refusal(_new), contains('never learnt'));
      await ApiConfig.rememberStoreId(_old, 'some-other-store');
      expect(await refusal(_new), contains('is another one'));
    });

    test('while the list of projects is fetched for the check: refused', () async {
      await ApiConfig.nameStore(address: _new, name: 'http://pi:9999', id: store.storeId!);
      net.intercept = (_, path) => path == '/projects' ? http.Response('{}', 500) : null;
      expect(await refusal(_new), contains('could not check for unsent changes'));
      expect(ApiConfig.storeNameOf(_new), 'http://pi:9999');
    });
  });

  group('an address the app used before under a name of its own', () {
    Future<(ServerProjectRoot, ServerProjectRoot)> bothUsed(RemoteStorageService app) async {
      final a = ServerProjectRoot(serverUrl: _old, project: 'Gearbox');
      final b = ServerProjectRoot(serverUrl: _new, project: 'Gearbox');
      await ApiConfig.saveStore(storeUrl: _new, storeApiKey: 'store-key'); // as an app from before this did
      await writeOffline(app, b, 'New.didsa', 'saved at the new address');
      await ApiConfig.saveStore(storeUrl: _old, storeApiKey: 'store-key');
      await writeOffline(app, a, 'Old.didsa', 'saved at the old address');
      return (a, b);
    }

    test('unsent changes under both: refused until they are sent, then both are sent once', () async {
      final app = newApp();
      final (a, b) = await bothUsed(app);
      expect(await refusal(_new), allOf(contains('unsent changes'), contains('Gearbox')));

      final typed = await type(_new);
      expect(typed!.note, allOf(contains('kept apart'), contains('Gearbox')));
      expect(ApiConfig.storeName, _new);
      await app.sync(b);
      await type(_old);
      expect(ApiConfig.storeName, _old, reason: 'it has unsent changes of its own');
      await moveTo(_new);
      expect(ApiConfig.storeName, _old);
      await app.sync(a);
      expect(utf8.decode(store.bytesOf('Gearbox', 'New.didsa')!), 'saved at the new address');
      expect(utf8.decode(store.bytesOf('Gearbox', 'Old.didsa')!), 'saved at the old address');
      expect([store.historyLength('Gearbox', 'New.didsa'), store.historyLength('Gearbox', 'Old.didsa')], [1, 1]);
    });

    test('a project left open under the other name goes on working after the move', () async {
      final app = newApp();
      final b = ServerProjectRoot(serverUrl: _new, project: 'Gearbox');
      await moveTo(_new);
      await app.writeFile(b, 'Part.didsa', _bytes('from the open project'));
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'from the open project');
    });
  });

  group('typing an address', () {
    test('back to the old one, and forward again: the same store each way', () async {
      final app = newApp();
      final root = app.rootFor('Gearbox');
      await moveTo(_new);
      final back = await type(_old);
      expect(back!.note, contains('the same storage'));
      expect((ApiConfig.storeUrl, ApiConfig.storeName), (_old, _old));
      await writeOffline(app, root, 'Part.didsa', 'made after going back');
      await type(_new);
      expect((ApiConfig.storeUrl, ApiConfig.storeName), (_new, _old));
      await app.sync(root);
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'made after going back');
    });

    test('a new one for the same store: the same, and said', () async {
      net.stores['https://tunnel.test'] = store;
      final typed = await type('https://tunnel.test/');
      expect(typed!.note, contains('It is the same storage as $_old'));
      expect((ApiConfig.storeUrl, ApiConfig.storeName), ('https://tunnel.test', _old));
    });

    test('one that is known, while the store in use does not answer: asked; no keeps it apart', () async {
      await ApiConfig.rememberStoreId(_old, store.storeId!);
      net.down.add(_old);
      await type(_new, answer: false);
      expect(ApiConfig.storeName, _new);
      await install({'project_store_url': _old, 'project_store_api_key': 'store-key', 'server_url': 'http://pi:8000', 'api_key': 'server-key'});
      await ApiConfig.rememberStoreId(_old, store.storeId!);
      await type(_new, answer: true);
      expect(ApiConfig.storeName, _old);
    });

    test('one that does not answer, or has no ID: saved as ever, under its own name', () async {
      net.down.add('http://pi:9000');
      net.stores['http://pi:9000'] = store;
      await type('http://pi:9000');
      expect((ApiConfig.storeUrl, ApiConfig.storeName), ('http://pi:9000', 'http://pi:9000'));
      net.stores['http://pi:9001'] = FakeProjectStore()..storeId = null;
      await type('http://pi:9001');
      expect(ApiConfig.storeName, 'http://pi:9001');
    });

    test('the store it is the same as was used before the one in use now', () async {
      await ApiConfig.rememberStoreId(_old, store.storeId!);
      net.stores['http://third:8200'] = FakeProjectStore();
      await type('http://third:8200');
      expect(ApiConfig.storeName, 'http://third:8200');
      await type(_new, answer: true); // no key is kept for the old address, so it cannot be asked
      expect(ApiConfig.storeName, _old);
    });

    test("the old address now reaches another store: that one gets nothing of the first one's", () async {
      final app = newApp();
      final root = app.rootFor('Gearbox');
      await moveTo(_new);
      await writeOffline(app, root, 'Part.didsa', 'for the first store');
      for (final (what, intruder) in [
        ('another store', FakeProjectStore()),
        ('a copy', FakeProjectStore()..storeId = store.storeId),
      ]) {
        intruder.createProject('Gearbox');
        net.stores[_old] = intruder;
        final typed = await type(_old);
        expect(typed!.note, contains('Another storage answers'), reason: what);
        expect(ApiConfig.storeName, isNot(_old), reason: what);
        await restart();
        final other = app.rootFor('Gearbox');
        expect(other.persistedKey, isNot(root.persistedKey));
        await app.writeFile(other, 'Own.didsa', _bytes('its own'));
        await expectLater(app.sync(root), throwsA(isA<StorageException>()), reason: 'the first store is not reached now');
        expect(intruder.livePaths('Gearbox'), ['Own.didsa']);

        await type(_new);
        expect(ApiConfig.storeName, _old);
      }
      await app.sync(root);
      expect(store.livePaths('Gearbox'), ['Part.didsa']);
    });

    test('keys: the typed key goes only to the typed address, and no key means no request', () async {
      net.stores['http://pi:9000'] = store;
      await type('http://pi:9000', key: 'typed-key');
      expect(net.keysSentTo('http://pi:9000').toSet(), {'typed-key'});
      expect(net.keysSentTo(_old).toSet(), {'store-key'});
      net.requests.clear();
      net.stores['http://pi:9001'] = store;
      await type('http://pi:9001', key: '');
      expect(net.keysSentTo('http://pi:9001'), isEmpty);
    });
  });

  group('an app that never moves', () {
    test('keeps its project key, and learning the ID changes no other setting', () async {
      final settings = Map.of(disk.values);
      final root = newApp().rootFor('Gearbox');
      expect(root.persistedKey, 'server:$_old|Gearbox');
      expect(await mover.offer(), _new);
      expect(Map.of(disk.values)..remove('flutter.project_store_names'), settings);
      expect(newApp().rootFor('Gearbox').persistedKey, root.persistedKey);
      final writes = disk.writes;
      await mover.offer();
      expect(disk.writes, writes, reason: 'an ID already known is not written again');
    });

    test('a store made anew at the same address stays under the same name', () async {
      await mover.offer();
      net.stores[_old] = FakeProjectStore()..createProject('Gearbox');
      await mover.offer();
      expect(ApiConfig.storeName, _old);
      expect(ApiConfig.storeIdAt(_old), net.stores[_old]!.storeId);
    });

    test('damaged names are ignored', () async {
      for (final damaged in ['{', '[]', '{"a":1}', '{"$_old":{"name":1,"id":"x"}}']) {
        await install({'project_store_url': _old, 'project_store_names': damaged});
        expect(ApiConfig.storeName, _old, reason: damaged);
      }
    });
  });

  test('unsent work is found on the disk even when its record is damaged', () async {
    final sync = SyncStore(directory: Directory('${temp.path}/sync'));
    final root = ServerProjectRoot(serverUrl: _old, project: 'Gearbox');
    expect(await sync.hasUnsent(root), isFalse);
    expect(Directory('${temp.path}/sync').listSync(), isEmpty, reason: 'looking makes nothing');
    await writeOffline(newApp(), root, 'Part.didsa', 'unsent');
    expect(await sync.hasUnsent(root), isTrue);
    final record = Directory('${temp.path}/sync').listSync(recursive: true).whereType<File>().singleWhere((f) => f.path.endsWith('sync.json'));
    record.writeAsStringSync('{"queue": [');
    expect(await sync.hasUnsent(root), isTrue);
  });
}
