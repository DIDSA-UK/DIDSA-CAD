// Moving to another address of the same store (`docs/one-server-scope.md` section 5): nothing on the device may be lost, sent twice, or sent
// to another store. The real sync store and file cache on disk, fake stores behind addresses, and settings that can be cut off between any
// two writes. The settings go through the plugin's channel here, so this file never calls `SharedPreferences.setMockInitialValues`.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/home/storage_screen.dart';
import 'package:didsa_cad_client/server_extras.dart';
import 'package:didsa_cad_client/storage/file_cache.dart';
import 'package:didsa_cad_client/storage/project_root.dart';
import 'package:didsa_cad_client/storage/server/remote_storage_service.dart';
import 'package:didsa_cad_client/storage/server/server_sync_chip.dart';
import 'package:didsa_cad_client/storage/server/store_mover.dart';
import 'package:didsa_cad_client/storage/server/sync_conflicts.dart';
import 'package:didsa_cad_client/storage/server/sync_state.dart';
import 'package:didsa_cad_client/storage/storage_service.dart';
import 'package:didsa_cad_client/viewport3d/session_settings_screen.dart';

import 'support/fake_project_store.dart';
import 'support/fake_store_network.dart';
import 'support/in_memory_stores.dart';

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

  Future<String?> offer() async => (await mover.look()).offer;
  Future<bool> isUnsettled() async => (await mover.look()).unsettled;

  /// The app is started again: only what reached the disk is left.
  Future<void> restart() async {
    disk.writesLeft = null;
    RemoteStorageService.namesInUse.clear();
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

  /// "Send them to this storage…", for the unsent changes filed under [name].
  Future<void> takeOver(String name, {bool? answer = true}) async {
    final check = await mover.checkTakeOver(name);
    expect(check, isA<MoveAllowed>(), reason: check is MoveRefused ? check.message : null);
    expect((check as MoveAllowed).question, answer == null ? isNull : isNotNull);
    if (answer != false) expect(await mover.takeOver(name, check as TakeOverAllowed), isEmpty);
  }

  Future<void> sendUnsent() async {
    final app = newApp();
    expect((await app.sync(app.rootFor('Gearbox'))).error, isNull);
  }

  Future<String> takeOverRefusal(String name) async {
    final check = await mover.checkTakeOver(name);
    expect(check, isA<MoveRefused>());
    return (check as MoveRefused).message;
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
    await StoreMover.saveTyped(address, key, typed, yes: answer ?? true);
    return typed;
  }

  Future<String> read(RemoteStorageService app, ServerProjectRoot root, String path) async =>
      utf8.decode(await app.readFile((await app.resolve(root, path))!));

  /// Records as they were before they said whose they are.
  void dropRootsFromRecords() {
    for (final file in Directory('${temp.path}/sync').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('sync.json'))) {
      file.writeAsStringSync(jsonEncode((jsonDecode(file.readAsStringSync()) as Map)..remove('root')));
    }
  }

  Future<void> writeOffline(RemoteStorageService app, ServerProjectRoot root, String path, String text) async {
    net.down.addAll([_old, _new]);
    await app.writeFile(root, path, _bytes(text));
    net.down.clear();
  }

  /// The app was used at the new address before, by a version that kept no names, and has an unsent change from then.
  Future<void> unsentAtNew(String project) async {
    await ApiConfig.saveStore(storeUrl: _new, storeApiKey: 'store-key');
    await writeOffline(newApp(), ServerProjectRoot(serverUrl: _new, project: project), 'Part.didsa', 'unsent');
    await ApiConfig.saveStore(storeUrl: _old, storeApiKey: 'store-key');
    await restart();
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

  // The local copies are written on the side, and one may still be landing.
  tearDown(() async {
    for (var tries = 0; temp.existsSync(); tries++) {
      try {
        await temp.delete(recursive: true);
      } on FileSystemException {
        if (tries == 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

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

      expect(await offer(), _new);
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
      expect(await offer(), isNull);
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
      expect(await offer(), _new);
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
      expect(await offer(), isNull);
      expect(await refusal(_new), contains('too old to say which one it is'));
    });

    test('an older server, no server, no storage, or already there: nothing offered', () async {
      net.services = null;
      expect(await offer(), isNull);
      net.services = {'store': 'http://elsewhere/store'};
      expect(await offer(), isNull);
      net.services = {'store': '/store'};
      net.down.add('http://pi:8000');
      expect(await offer(), isNull);
      net.down.clear();
      await type('');
      expect(await offer(), isNull);
      await type(_new, answer: true); // it has the ID the old address had, which has no key now and cannot be asked
      expect(await offer(), isNull);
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
      await offer(); // the ID is learnt by using the store
      final app = newApp();
      final root = app.rootFor('Gearbox');
      await writeOffline(app, root, 'Part.didsa', 'unsent');
      net.down.add(_old);
      expect(await offer(), _new);
      await moveTo(_new, answer: false);
      expect(ApiConfig.storeUrl, _old);
      await moveTo(_new, answer: true);
      await app.sync(root);
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'unsent');
    });

    test('the old address, whose ID was never learnt, or was another', () async {
      net.down.add(_old);
      expect(await offer(), isNull);
      expect(await refusal(_new), contains('never learnt'));
      await ApiConfig.rememberStoreId(_old, 'some-other-store');
      expect(await refusal(_new), contains('is another one'));
    });

    test('while the projects are listed, to tell whose an old record is: refused', () async {
      await unsentAtNew('Gearbox');
      dropRootsFromRecords();
      net.intercept = (_, path) => path == '/projects' ? http.Response('{}', 500) : null;
      expect(await refusal(_new), contains('could not check for unsent changes'));
      net.intercept = null;
      expect(await refusal(_new), allOf(contains('unsent changes'), contains('Gearbox')));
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
      await restart();
      return (a, b);
    }

    test('unsent changes under both: refused until they are sent, then both are sent once', () async {
      var app = newApp();
      final (a, b) = await bothUsed(app);
      expect(await refusal(_new), allOf(contains('unsent changes'), contains('Gearbox')));

      final typed = await type(_new);
      expect(typed!.note, allOf(contains('kept apart'), contains('Gearbox')));
      expect(ApiConfig.storeName, _new);
      app = newApp();
      await app.sync(b);
      final back = await type(_old);
      expect(back!.note, contains('kept apart'));
      expect(ApiConfig.storeName, _old, reason: 'it has unsent changes of its own');
      expect(await refusal(_new), contains('start the app again'), reason: 'its project may still be open');
      await restart();
      app = newApp();
      await moveTo(_new);
      expect(ApiConfig.storeName, _old);
      await app.sync(a);
      expect(utf8.decode(store.bytesOf('Gearbox', 'New.didsa')!), 'saved at the new address');
      expect(utf8.decode(store.bytesOf('Gearbox', 'Old.didsa')!), 'saved at the old address');
      expect([store.historyLength('Gearbox', 'New.didsa'), store.historyLength('Gearbox', 'Old.didsa')], [1, 1]);
    });

    test('a project opened under the name an address would lose: kept apart, and its later saves are sent', () async {
      await ApiConfig.rememberStoreId(_old, store.storeId!);
      net.down.add(_old);
      await type(_new, answer: false);
      final app = newApp();
      final root = app.rootFor('Gearbox');
      app.beginSession(root);
      net.down.clear();
      final typed = await type(_old);
      expect(typed!.note, contains('It is the same storage as $_new'));
      // The one that would change its name is the old address, which nothing is open under.
      expect((ApiConfig.storeUrl, ApiConfig.storeName), (_old, _new));
      await writeOffline(app, root, 'Part.didsa', 'from the open project');
      await restart();
      expect(newApp().rootFor('Gearbox'), root);
      await newApp().sync(root);
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'from the open project');
    });

    test('unsent work of a project the store does not list now is asked about: it can never be sent, so it must not block for good', () async {
      await unsentAtNew('Renamed on the server');
      expect((await mover.checkMove(_new) as MoveAllowed).question, allOf(contains('not on the server now'), contains('Renamed on the server')));
      await moveTo(_new, answer: false);
      expect(ApiConfig.storeUrl, _old);
      // From before records said whose they are, it can only be asked about without a name.
      dropRootsFromRecords();
      expect((await mover.checkMove(_new) as MoveAllowed).question, contains('not on the server now'));
      await moveTo(_new, answer: true);
      expect((await SyncStore(directory: Directory('${temp.path}/sync')).unsent()), hasLength(1), reason: 'it stays on the device');
    });

    test('one project that is listed and one that is not: refused for the first', () async {
      await unsentAtNew('Renamed on the server');
      await unsentAtNew('Gearbox');
      expect(await refusal(_new), allOf(contains('Gearbox'), isNot(contains('Renamed on the server'))));
    });

    test('an old record of the project in use is not a question', () async {
      final app = newApp();
      await writeOffline(app, app.rootFor('Gearbox'), 'Part.didsa', 'unsent');
      dropRootsFromRecords();
      await restart();
      await moveTo(_new);
    });

    test('unsent work of another store that used to be at the address is neither in the way nor sent there', () async {
      final gone = net.stores[_new] = FakeProjectStore()..createProject('Gearbox');
      await type(_new);
      var app = newApp();
      final goneRoot = app.rootFor('Gearbox');
      await writeOffline(app, goneRoot, 'Part.didsa', 'for the store that was here');
      await type(_old);
      await restart();
      net.stores[_new] = store;
      await moveTo(_new);
      app = newApp();
      expect(app.rootFor('Gearbox').serverUrl, _old);
      await app.sync(app.rootFor('Gearbox'));
      expect(store.livePaths('Gearbox'), isEmpty);

      // Wherever that store turns up, what was meant for it is found by its ID.
      net.stores['http://pi:9000'] = gone;
      await type('http://pi:9000', answer: true);
      expect(app.rootFor('Gearbox'), goneRoot);
      await app.sync(goneRoot);
      expect(utf8.decode(gone.bytesOf('Gearbox', 'Part.didsa')!), 'for the store that was here');
      expect(store.livePaths('Gearbox'), isEmpty);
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

    test('one with no key or a wrong one yet is compared when it is right', () async {
      await ApiConfig.rememberStoreId(_old, store.storeId!);
      final app = newApp();
      await writeOffline(app, app.rootFor('Gearbox'), 'Part.didsa', 'unsent');
      for (final key in ['', 'wrong']) {
        final typed = await type(_new, key: key);
        expect(typed!.answer.identity, isNull);
        expect(ApiConfig.storeName, _new);
        expect(await isUnsettled(), isFalse, reason: 'it cannot be asked yet');
      }
      expect((await mover.checkTyped('http://pi:9000', 'k')).note, contains('kept for that address'));
      await ApiConfig.saveStore(storeUrl: _new, storeApiKey: 'store-key');
      expect(await isUnsettled(), isTrue);
      expect(await ApiConfig.rememberStoreId(_new, store.storeId!), isFalse, reason: 'the home screen does not settle it either');
      expect(StoreMover.needsCheck(_new), isTrue);
      await type(_new, answer: true);
      expect(ApiConfig.storeName, _old);
      await app.sync(app.rootFor('Gearbox'));
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'unsent');
      expect(await isUnsettled(), isFalse);
    });

    test('one kept apart earlier, while the store in use has the same ID and does not answer: asked', () async {
      await ApiConfig.nameStore(address: _new, name: _new, id: store.storeId!);
      await ApiConfig.nameStore(address: _old, name: _old, id: store.storeId!);
      net.down.add(_old);
      await type(_new, answer: true);
      expect(ApiConfig.storeName, _old);
    });

    test('a copy, proved to be another store, is not asked about by an older address of the store it was copied from', () async {
      await moveTo(_new);
      net.down.add(_old);
      net.stores['http://copy'] = FakeProjectStore()..storeId = store.storeId;
      await type('http://copy');
      expect(ApiConfig.storeName, 'http://copy');
    });

    test('an open project never saves into the store that has taken over its address', () async {
      final app = newApp();
      final root = app.rootFor('Gearbox');
      app.beginSession(root);
      await moveTo(_new);
      final other = FakeProjectStore()..createProject('Gearbox');
      net.stores[_old] = other;
      net.stores['http://other'] = other;
      await type('http://other');
      await type(_old);
      expect(ApiConfig.storeName, isNot(_old));
      try {
        await app.writeFile(root, 'Part.didsa', _bytes('for the first store'));
      } on StorageException {
        // Refused, and kept.
      }
      expect(other.livePaths('Gearbox'), isEmpty);
      await type(_new);
      await app.sync(root);
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'for the first store');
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
        await restart();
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

  group('a name belongs to one store', () {
    /// The app has an unsent change for the store at the old address, whose ID it knows. Then another store takes that address.
    Future<(ServerProjectRoot, FakeProjectStore)> replaced() async {
      final app = newApp();
      final root = app.rootFor('Gearbox');
      await offer();
      await writeOffline(app, root, 'Part.didsa', 'for the first store');
      await restart();
      final second = net.stores[_old] = FakeProjectStore()..createProject('Gearbox');
      return (root, second);
    }

    test('another one at its address: it gets a name of its own, and the unsent change is shown and waits for the first', () async {
      final (root, second) = await replaced();
      expect((await type(_old))!.note, contains('is not sent here'));
      expect(ApiConfig.storeName, isNot(_old));
      expect(await mover.leftBehind(), {_old: {'Gearbox'}});
      final app = newApp();
      await app.sync(app.rootFor('Gearbox'));
      await expectLater(app.sync(root), throwsA(isA<StorageException>()));
      expect(second.livePaths('Gearbox'), isEmpty);
      expect(await isUnsettled(), isFalse);

      await type(_new, answer: true); // the first store, found by its ID; what is at the old address is not it
      expect(app.rootFor('Gearbox'), root);
      expect(await mover.leftBehind(), isEmpty);
      await app.sync(root);
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'for the first store');
      expect(second.livePaths('Gearbox'), isEmpty);
    });

    test('another one at its address, and the user says it took the first one\'s place', () async {
      final (root, second) = await replaced();
      expect(await takeOverRefusal(_old), contains('Save and check'), reason: 'it is not settled yet what is here');
      await type(_old);
      await takeOver(_old, answer: false);
      expect(ApiConfig.storeName, isNot(_old));
      await takeOver(_old);
      expect(ApiConfig.storeIdOf(_old), store.storeId, reason: 'no name changes');
      expect(await mover.leftBehind(), isEmpty);
      await restart();
      await sendUnsent();
      expect(utf8.decode(second.bytesOf('Gearbox', 'Part.didsa')!), 'for the first store');
      expect(second.historyLength('Gearbox', 'Part.didsa'), 1);
    });

    test('a store kept apart by "no" does not get the name of a third one that was at its address', () async {
      final gone = net.stores[_new] = FakeProjectStore()..createProject('Gearbox');
      await type(_new);
      final goneRoot = newApp().rootFor('Gearbox');
      await writeOffline(newApp(), goneRoot, 'Part.didsa', 'for the one that is gone');
      await type(_old);
      await restart();
      net.stores[_new] = store;
      net.down.add(_old);
      await type(_new, answer: false);
      expect(ApiConfig.storeName, isNot(anyOf(_old, _new)));
      expect(ApiConfig.storeIdOf(_new), gone.storeId);
      final app = newApp();
      await app.sync(app.rootFor('Gearbox'));
      expect(store.livePaths('Gearbox'), isEmpty);
    });

    test('two addresses with one name, and the one in use now reaches another store: the other keeps the name', () async {
      final app = newApp();
      final root = app.rootFor('Gearbox');
      await moveTo(_new);
      await writeOffline(app, root, 'Part.didsa', 'unsent');
      final other = net.stores[_new] = FakeProjectStore()..createProject('Gearbox');
      expect(await isUnsettled(), isTrue);
      await type(_old);
      expect(ApiConfig.storeName, _old);
      await app.sync(root);
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'unsent');
      await type(_new);
      expect(ApiConfig.storeName, isNot(_old));
      expect(other.livePaths('Gearbox'), isEmpty);
    });

    test('its old address now reaches another store: it is still found by its ID, after asking', () async {
      final (root, _) = await replaced();
      net.stores['http://third'] = FakeProjectStore();
      await type('http://third');
      expect(ApiConfig.storeName, 'http://third');
      await type(_new, answer: true);
      expect(newApp().rootFor('Gearbox'), root);
    });

    test('the store in use does not answer and was never learnt: asked if something is unsent there', () async {
      net.down.add(_old);
      await type(_new);
      expect(ApiConfig.storeName, _new);
      await install({'project_store_url': _old, 'project_store_api_key': 'store-key', 'server_url': 'http://pi:8000', 'api_key': 'server-key'});
      final app = newApp();
      final root = app.rootFor('Gearbox');
      await writeOffline(app, root, 'Part.didsa', 'unsent');
      net.down.add(_old);
      final typed = await type(_new, answer: true);
      expect(typed!.question, contains('never learnt'));
      await app.sync(root);
      expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'unsent');
    });
  });

  group('unsent changes under another name are never out of sight:', () {
    /// An unsent change filed for the old address, and one for the new address.
    Future<ServerProjectRoot> unsentAtBoth() async {
      final first = ServerProjectRoot(serverUrl: _old, project: 'Gearbox');
      await writeOffline(newApp(), first, 'Old.didsa', 'under the old name');
      await unsentAtNew('Gearbox');
      return first;
    }

    Future<void> sendHere() async {
      final app = newApp();
      await app.sync(app.rootFor('Gearbox'));
      await restart();
    }

    FakeProjectStore madeAnew(List<String> addresses) {
      final second = FakeProjectStore()..createProject('Gearbox');
      for (final address in addresses) {
        net.stores[address] = second;
      }
      return second;
    }

    test('nothing to tell when all of it is for the storage in use, or there is none', () async {
      expect(await mover.leftBehind(), isEmpty);
      await writeOffline(newApp(), newApp().rootFor('Gearbox'), 'Part.didsa', 'unsent');
      expect(await mover.leftBehind(), isEmpty);
      await moveTo(_new);
      expect(await mover.leftBehind(), isEmpty);
      dropRootsFromRecords();
      expect(await mover.leftBehind(), isEmpty, reason: 'an old record of the project in use');
      net.down.addAll([_old, _new]);
      expect(await mover.leftBehind(), isEmpty, reason: 'an old record is not told when it cannot be matched just now');
    });

    test('old records: matched to a name the app knows, else told without one', () async {
      await unsentAtBoth();
      dropRootsFromRecords();
      expect(await mover.leftBehind(), {'': <String>{}});
      await ApiConfig.nameStore(address: _new, name: _new, id: 'known-by-now');
      expect(await mover.leftBehind(), {_new: {'Gearbox'}});
    });

    test('made anew, and used at its other address', () async {
      final first = ServerProjectRoot(serverUrl: _old, project: 'Gearbox');
      await offer();
      await writeOffline(newApp(), first, 'Old.didsa', 'for the first store');
      await restart();
      final second = madeAnew([_old, _new]);
      await type(_new);
      expect(await mover.leftBehind(), {_old: {'Gearbox'}});
      await sendHere();
      expect(second.livePaths('Gearbox'), isEmpty);
      await takeOver(_old);
      await sendUnsent();
      expect(second.livePaths('Gearbox'), ['Old.didsa']);
    });

    test('made anew after the app has moved', () async {
      final root = newApp().rootFor('Gearbox');
      await moveTo(_new);
      await writeOffline(newApp(), root, 'Part.didsa', 'unsent');
      await restart();
      final second = madeAnew([_new]);
      net.down.add(_old);
      expect(await isUnsettled(), isTrue);
      await type(_new);
      expect(await mover.leftBehind(), {_old: {'Gearbox'}});
      await takeOver(_old);
      await sendUnsent();
      expect(second.livePaths('Gearbox'), ['Part.didsa']);
    });

    test('made anew after the app has moved, and only the old address answers', () async {
      final root = newApp().rootFor('Gearbox');
      await moveTo(_new);
      await writeOffline(newApp(), root, 'Part.didsa', 'unsent');
      await restart();
      final second = madeAnew([_old]);
      net.down.add(_new);
      await type(_old);
      expect(second.livePaths('Gearbox'), isEmpty);
      expect(await mover.leftBehind(), {_old: {'Gearbox'}});
      await takeOver(_old);
      await sendUnsent();
      expect(second.livePaths('Gearbox'), ['Part.didsa']);
    });

    test('made anew while a project is open and nothing is queued: its next save does not go there', () async {
      final app = newApp();
      final root = app.rootFor('Gearbox');
      await offer();
      app.beginSession(root);
      final second = madeAnew([_old]);
      await type(_old);
      try {
        await app.writeFile(root, 'Part.didsa', _bytes('for the first store'));
      } on StorageException {
        // Refused, and kept.
      }
      expect(second.livePaths('Gearbox'), isEmpty);
    });

    for (final learnt in [true, false]) {
      test('kept apart, and the first address never comes back (${learnt ? 'ID known' : 'ID never learnt'})', () async {
        if (learnt) await offer();
        await unsentAtBoth();
        net.down.add(_old);
        expect((await type(_new))!.note, contains('kept apart for now'));
        await restart();
        expect(await mover.leftBehind(), {_old: {'Gearbox'}});
        await takeOver(_old);
        expect(ApiConfig.storeName, _new);
        expect(await mover.leftBehind(), isEmpty);
        await sendUnsent();
        expect(store.livePaths('Gearbox'), unorderedEquals(['Old.didsa', 'Part.didsa']));
        expect(store.historyLength('Gearbox', 'Old.didsa'), 1);
      });
    }

    test('kept apart, by way of a third address, the button, and back', () async {
      await unsentAtBoth();
      net.down.add(_old);
      await type(_new);
      await sendHere();
      net.stores['http://pi:9000'] = store;
      for (final address in ['http://pi:9000', _new, 'http://pi:9000']) {
        await type(address);
        expect(await mover.leftBehind(), {_old: {'Gearbox'}}, reason: address);
      }
      await moveTo(_new);
      expect(await mover.leftBehind(), {_old: {'Gearbox'}});
      await takeOver(_old);
      await sendUnsent();
      expect(store.livePaths('Gearbox'), contains('Old.didsa'));
    });

    test('kept apart by a wrong "no", which can be put right', () async {
      final first = ServerProjectRoot(serverUrl: _old, project: 'Gearbox');
      await offer();
      await writeOffline(newApp(), first, 'Old.didsa', 'under the old name');
      await restart();
      net.down.add(_old);
      await type(_new, answer: false);
      expect(await mover.leftBehind(), {_old: {'Gearbox'}});
      await takeOver(_old);
      await sendUnsent();
      expect(store.livePaths('Gearbox'), ['Old.didsa']);
    });

    test('kept apart, then the first address reaches a third store', () async {
      await unsentAtBoth();
      net.down.add(_old);
      await type(_new);
      await sendHere();
      net.down.clear();
      final third = madeAnew([_old]);
      expect(await mover.leftBehind(), {_old: {'Gearbox'}});
      await takeOver(_old);
      await sendUnsent();
      expect(store.livePaths('Gearbox'), contains('Old.didsa'));
      expect(third.livePaths('Gearbox'), isEmpty);
    });

    test('joined although something that can never be sent stays: the name stays, and it is still told', () async {
      await unsentAtNew('Deleted on the server');
      await type(_new, answer: true);
      for (final address in [_new, _old, _new]) {
        await type(address);
        expect(ApiConfig.storeName, _old);
      }
      expect(await mover.leftBehind(), {_new: {'Deleted on the server'}});
    });

    test('changes for another store that answers with its own key-less address are not taken over', () async {
      final other = FakeProjectStore(apiKey: 'server-key')..createProject('Gearbox');
      net.stores[_new] = other;
      await ApiConfig.saveStore(storeUrl: _new, storeApiKey: '');
      await offer();
      await writeOffline(newApp(), newApp().rootFor('Gearbox'), 'Part.didsa', 'for the server\'s own');
      await type(_old);
      await restart();
      expect(await mover.leftBehind(), {_new: {'Gearbox'}});
      expect(await takeOverRefusal(_new), contains('is another one and answers'));
    });

    test('taken over by a store that lacks the project: it is made there, and the changes can be sent', () async {
      final first = ServerProjectRoot(serverUrl: _old, project: 'Gearbox');
      await offer();
      await writeOffline(newApp(), first, 'Old.didsa', 'for the first store');
      await restart();
      final empty = net.stores[_old] = FakeProjectStore();
      await type(_old);
      expect((await mover.checkTakeOver(_old) as MoveAllowed).question, contains('Not on this storage now: Gearbox'));
      await takeOver(_old);
      final app = newApp();
      expect((await app.listProjects()).map((p) => p.name), ['Gearbox']);
      await app.sync(app.rootFor('Gearbox'));
      expect(empty.livePaths('Gearbox'), ['Old.didsa']);
    });

    test('taken over by a store with a file of the same name and version: asked, never replaced', () async {
      final root = newApp().rootFor('Gearbox');
      store.write('Gearbox', 'Part.didsa', _bytes('v1'));
      await offer();
      final app = newApp();
      await read(app, root, 'Part.didsa');
      await writeOffline(app, root, 'Part.didsa', 'my change');
      final second = madeAnew([_old])..write('Gearbox', 'Part.didsa', _bytes('newer work of another device'));
      await type(_old);
      expect(await takeOverRefusal(_old), contains('Start the app again'), reason: 'what a running app holds would be written over it');
      await restart();
      await takeOver(_old);
      final again = newApp();
      final here = again.rootFor('Gearbox');
      final report = await again.sync(here);
      expect(report.conflicts.map((c) => c.path), ['Part.didsa']);
      expect(utf8.decode(second.bytesOf('Gearbox', 'Part.didsa')!), 'newer work of another device');
      await again.resolveConflicts(here, {'Part.didsa': ConflictChoice.keepMine});
      await again.sync(here);
      expect(utf8.decode(second.bytesOf('Gearbox', 'Part.didsa')!), 'my change');
    });

    test('a take-over leaves the rest under the old name as it was: other projects, copies, the address', () async {
      store
        ..createProject('Bracket')
        ..write('Bracket', 'Part.didsa', _bytes('first store'));
      await offer();
      final bracket = ServerProjectRoot(serverUrl: _old, project: 'Bracket');
      expect(await read(newApp(), bracket, 'Part.didsa'), 'first store');
      await writeOffline(newApp(), ServerProjectRoot(serverUrl: _old, project: 'Gearbox'), 'Old.didsa', 'x');
      await restart();
      final second = madeAnew([_new])
        ..createProject('Bracket')
        ..write('Bracket', 'Part.didsa', _bytes('second store'));
      net.down.add(_old);
      await type(_new);
      await takeOver(_old);
      final app = newApp();
      expect(await read(app, app.rootFor('Bracket'), 'Part.didsa'), 'second store');
      await type(_old); // still down
      expect((ApiConfig.storeName, ApiConfig.storeIdOf(_old)), (_old, store.storeId));
      expect(await read(newApp(), bracket, 'Part.didsa'), 'first store', reason: 'its copy still opens offline');
      expect(second.livePaths('Gearbox'), isEmpty);
    });

    test('a project that cannot be made, or a save already waiting there, stays listed and holds up nothing else', () async {
      await offer();
      for (final project in ['Gearbox', 'Bracket', 'Lid']) {
        await writeOffline(newApp(), ServerProjectRoot(serverUrl: _old, project: project), 'Part.didsa', 'first $project');
      }
      await restart();
      final second = net.stores[_old] = FakeProjectStore()..createProject('Gearbox')..createProject('Lid');
      await type(_old);
      await writeOffline(newApp(), newApp().rootFor('Lid'), 'Part.didsa', 'made here');
      await restart();
      final check = await mover.checkTakeOver(_old) as TakeOverAllowed;
      expect(check.missing, {'Bracket'});
      second.createProject('Bracket'); // made by another device in between: refused when this one makes it
      final stayed = await mover.takeOver(_old, check);
      expect(stayed.keys, {'Bracket', 'Lid'});
      expect(stayed['Bracket'], contains('already exists'));
      expect(stayed['Lid'], contains('Send that one first'));
      expect(await mover.leftBehind(), {_old: {'Bracket', 'Lid'}});
      await sendUnsent();
      expect(utf8.decode(second.bytesOf('Gearbox', 'Part.didsa')!), 'first Gearbox');
      await takeOverRefusal(_old);
      await restart();
      final again = await mover.checkTakeOver(_old) as TakeOverAllowed;
      expect((await mover.takeOver(_old, again)).keys, {'Lid'});
    });

    test('a damaged record of the project in use: nothing is handed over, and nothing in it is replaced', () async {
      await offer();
      final first = ServerProjectRoot(serverUrl: _old, project: 'Gearbox');
      await writeOffline(newApp(), first, 'Part.didsa', 'for the first store');
      await restart();
      madeAnew([_old]);
      await type(_old);
      final here = newApp().rootFor('Gearbox');
      await writeOffline(newApp(), here, 'Part.didsa', 'made here');
      await restart();
      for (final file in Directory('${temp.path}/sync').listSync(recursive: true).whereType<File>()) {
        if (file.path.endsWith('sync.json') && file.readAsStringSync().contains(jsonEncode(here.serverUrl))) file.writeAsStringSync('{');
      }
      expect((await mover.takeOver(_old, await mover.checkTakeOver(_old) as TakeOverAllowed))['Gearbox'], contains('damaged'));
      expect(utf8.decode((await SyncStore(directory: Directory('${temp.path}/sync')).getQueued(here, 'Part.didsa'))!), 'made here');
      expect(await mover.leftBehind(), {_old: {'Gearbox'}});
    });

    test('a copy kept after Take theirs stays where it is, and no sync drops it', () async {
      final (:app, :root, big: _) = await busyDevice();
      expect(await app.keptCopies(root), ['Mine.didsa']);
      await offer();
      await restart();
      madeAnew([_old]);
      await type(_old);
      await takeOver(_old);
      await sendUnsent();
      expect(utf8.decode((await newApp().keptCopy(root, 'Mine.didsa'))!), 'Mine.didsa mine');
    });

    test('a copy kept after Take theirs does not keep two names of one store apart', () async {
      final mine = SyncStore(directory: Directory('${temp.path}/sync'));
      final root = ServerProjectRoot(serverUrl: _new, project: 'Gearbox');
      (await mine.load(root)).mine['Mine.didsa'] = DateTime(2026);
      await mine.putMine(root, 'Mine.didsa', _bytes('mine'));
      await mine.save(root);
      await moveTo(_new);
      expect(utf8.decode((await mine.getMine(root, 'Mine.didsa'))!), 'mine');
    });

    test('a save whose bytes are gone does not stay listed for good', () async {
      await offer();
      final first = ServerProjectRoot(serverUrl: _old, project: 'Gearbox');
      await writeOffline(newApp(), first, 'Part.didsa', 'x');
      await SyncStore(directory: Directory('${temp.path}/sync')).deleteQueued(first, 'Part.didsa');
      await restart();
      madeAnew([_old]);
      await type(_old);
      final stayed = await mover.takeOver(_old, await mover.checkTakeOver(_old) as TakeOverAllowed);
      expect(stayed['Gearbox'], contains('Part.didsa are not on this device any more'));
      expect(await mover.leftBehind(), isEmpty);
    });

    test('another store answered for a while, and then the first one is back at its address: asked, since something is unsent', () async {
      await offer();
      await writeOffline(newApp(), ServerProjectRoot(serverUrl: _old, project: 'Gearbox'), 'Part.didsa', 'unsent');
      await restart();
      madeAnew([_old]);
      await type(_old);
      net.stores[_old] = store;
      expect(await isUnsettled(), isTrue);
      expect((await type(_old, answer: true))!.question, contains('back again, or an older copy'));
      expect((ApiConfig.storeName, await isUnsettled()), (_old, false));
      await sendUnsent();
      expect(store.livePaths('Gearbox'), ['Part.didsa']);
    });

    test('proved to be the same store: no question, and a save keeps the version it replaces', () async {
      store.write('Gearbox', 'Part.didsa', _bytes('v1'));
      final first = ServerProjectRoot(serverUrl: _old, project: 'Gearbox');
      await read(newApp(), first, 'Part.didsa');
      await writeOffline(newApp(), first, 'Part.didsa', 'v2');
      await ApiConfig.saveStore(storeUrl: _new, storeApiKey: 'server-key'); // as an app from before names did
      store = net.stores[_new] = net.stores[_old]!;
      await ApiConfig.saveStore(storeUrl: 'http://pi:8000/files', storeApiKey: 'store-key');
      net.stores['http://pi:8000/files'] = store;
      await restart();
      // No key is kept for the old address, so it is asked about; with a proof the version is kept.
      final check = await mover.checkTakeOver(_old) as TakeOverAllowed;
      expect(check.question, contains('has no key for it any more'));
      final proved = TakeOverAllowed(address: check.address, id: check.id, isProved: true, projects: check.projects, missing: check.missing);
      expect(await mover.takeOver(_old, proved), isEmpty);
      await sendUnsent();
      expect((utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), store.historyLength('Gearbox', 'Part.didsa')), ('v2', 2));
    });

    test('the question says that the first address answers as another one, or cannot be asked', () async {
      await writeOffline(newApp(), const ServerProjectRoot(serverUrl: _old, project: 'Gearbox'), 'Old.didsa', 'x');
      net.stores['http://pi:8000/files'] = FakeProjectStore(apiKey: 'server-key')..createProject('Gearbox');
      await ApiConfig.saveStore(storeUrl: 'http://pi:8000/files', storeApiKey: '');
      await restart();
      expect((await mover.checkTakeOver(_old) as MoveAllowed).question, contains('$_old was not asked, because this app has no key'));
      // At the server's own address the key is known, so it is asked.
      net.down.add('http://pi:8000/files');
      await writeOffline(newApp(), const ServerProjectRoot(serverUrl: 'http://pi:8000/files', project: 'Gearbox'), 'New.didsa', 'x');
      await ApiConfig.saveStore(storeUrl: _old, storeApiKey: 'store-key');
      await newApp().sync(const ServerProjectRoot(serverUrl: _old, project: 'Gearbox'));
      await restart();
      expect(await takeOverRefusal('http://pi:8000/files'), contains('is another one and answers'));
      net.stores['http://pi:8000/files'] = FakeProjectStore(apiKey: 'server-key');
      expect((await mover.checkTakeOver('http://pi:8000/files') as MoveAllowed).question, contains('answers just now, as another storage'));
    });

    test('with no storage set it is told too; a copy kept after Take theirs is not an unsent change', () async {
      await writeOffline(newApp(), const ServerProjectRoot(serverUrl: _old, project: 'Gearbox'), 'Old.didsa', 'x');
      await type('');
      expect(await mover.leftBehind(), {_old: {'Gearbox'}});
      dropRootsFromRecords();
      expect(await mover.leftBehind(), {'': <String>{}});
      final record = Directory('${temp.path}/sync').listSync(recursive: true).whereType<File>().singleWhere((f) => f.path.endsWith('sync.json'));
      record.writeAsStringSync('{"queue":[],"mine":{"Part.didsa":1}}');
      expect(await mover.leftBehind(), isEmpty);
    });

    test('a record that is not text any more does not hide the others', () async {
      await writeOffline(newApp(), const ServerProjectRoot(serverUrl: _old, project: 'Damaged'), 'Old.didsa', 'x');
      final record = Directory('${temp.path}/sync').listSync(recursive: true).whereType<File>().singleWhere((f) => f.path.endsWith('sync.json'));
      record.writeAsBytesSync([0xff, 0xfe, 0x80]);
      await unsentAtNew('Gearbox');
      expect(await mover.leftBehind(), {_new: {'Gearbox'}, '': <String>{}});
    });

    test('the storage in use does not answer: nothing is changed', () async {
      await unsentAtBoth();
      net.down.add(_old);
      expect(await mover.leftBehind(), {_new: {'Gearbox'}});
      expect(await takeOverRefusal(_new), contains('did not answer'));
    });

    test('the moved store is only offline, and its old address reaches another one', () async {
      final app = newApp();
      final root = app.rootFor('Gearbox');
      await moveTo(_new);
      await writeOffline(app, root, 'Part.didsa', 'unsent');
      net.stores[_old] = FakeProjectStore()..createProject('Gearbox');
      net.down.add(_new);
      expect((await type(_old))!.note, contains('Another storage answers'));
      net.down.clear();
      await type(_new);
      await app.sync(root);
      expect(store.livePaths('Gearbox'), ['Part.didsa']);
    });

    test('an ID learnt while an address is being named: both are kept', () async {
      await Future.wait([
        ApiConfig.nameStore(address: _new, name: _old, id: store.storeId!),
        ApiConfig.rememberStoreId('http://other', 'another-id'),
      ]);
      await restart();
      expect((ApiConfig.storeNameOf(_new), ApiConfig.storeIdOf('http://other')), (_old, 'another-id'));
    });

    test('a move whose first write failed can be tried again, and the name reaches the disk', () async {
      final check = await mover.checkMove(_new) as MoveAllowed;
      disk.writesLeft = 0;
      await expectLater(mover.move(check), throwsA(isA<PlatformException>()));
      expect(ApiConfig.storeNameOf(_new), _new);
      disk.writesLeft = null;
      await mover.move(check);
      await restart();
      expect((ApiConfig.storeUrl, ApiConfig.storeName), (_new, _old));
    });
  });

  group('another store at the address in use', () {
    late FakeProjectStore other;

    /// The same project, file name and version number in both stores: a plain "replace version 1" fits either.
    Future<({RemoteStorageService app, ServerProjectRoot root})> opened() async {
      for (final path in ['Part.didsa', 'Clash.didsa']) {
        store.write('Gearbox', path, _bytes('$path, first store'));
      }
      other = FakeProjectStore()..createProject('Gearbox');
      for (final path in ['Part.didsa', 'Clash.didsa']) {
        other.write('Gearbox', path, _bytes('$path, other store'));
      }
      final app = newApp();
      final root = app.rootFor('Gearbox');
      app.beginSession(root);
      for (final path in ['Part.didsa', 'Clash.didsa']) {
        await read(app, root, path);
      }
      return (app: app, root: root);
    }

    void expectOtherUntouched() {
      expect({for (final path in other.livePaths('Gearbox')) path: utf8.decode(other.bytesOf('Gearbox', path)!)},
          {for (final path in ['Part.didsa', 'Clash.didsa']) path: '$path, other store'});
      expect(other.requests.where((r) => !r.startsWith('GET ')), isEmpty);
    }

    Future<String?> cached(ServerProjectRoot root, String path) async {
      final copy = await FileCache(cacheDirectory: Directory('${temp.path}/cache')).get(root, path);
      return copy == null ? null : utf8.decode(copy.bytes);
    }

    test('is sent nothing and nothing is kept from it, whatever the app does; it goes on when the first one is back', () async {
      final (:app, :root) = await opened();
      net.stores[_old] = other;
      expect(await read(app, root, 'Part.didsa'), 'Part.didsa, first store', reason: 'the copy on the device');
      await app.writeFile(root, 'Part.didsa', _bytes('edit'));
      final outcome = await app.commit(root, [FileChange(path: 'New.didsa', bytes: _bytes('new'))]);
      expect(outcome.sent, isEmpty);
      expect(outcome.queued, ['New.didsa']);
      final report = await app.sync(root);
      expect(report.error, contains('Another storage answers at $_old'));
      expect(report.sent, isEmpty);
      await expectLater(app.renameFile(root, 'Clash.didsa', 'Other.didsa'), throwsA(isA<StorageException>()));
      await expectLater(app.createProject('Fresh'), throwsA(isA<StorageException>()));
      await expectLater(app.listProjects(), throwsA(isA<StorageException>().having((e) => e.message, 'message', contains('Save and check'))));
      expect(await app.listFiles(root), unorderedEquals(['Part.didsa', 'Clash.didsa', 'New.didsa']));
      expectOtherUntouched();
      expect(await cached(root, 'Clash.didsa'), 'Clash.didsa, first store');
      final summary = app.statusOf(root).value;
      expect((summary.toSend, summary.otherStore != null), (2, true));
      expect(summary.problems, isEmpty);
      expect(ServerSyncChip.describe(summary, const ColorScheme.light()).label, '2 to send · another storage');
      expect(SessionSettingsScreen.cloudStorageRefusal(app, root), isNull, reason: 'the Storage screen is where it is settled');

      net.stores[_old] = store;
      expect((await app.sync(root)).sent, unorderedEquals(['Part.didsa', 'New.didsa']));
      await app.sync(root);
      expect([for (final path in ['Part.didsa', 'New.didsa']) store.historyLength('Gearbox', path)], [2, 1]);
      expect(app.statusOf(root).value.otherStore, isNull);
      expectOtherUntouched();
    });

    test('a file the device has no copy of is not taken from it, and the reason is said', () async {
      final (:app, :root) = await opened();
      store.write('Gearbox', 'Later.didsa', _bytes('first'));
      other.write('Gearbox', 'Later.didsa', _bytes('other'));
      final handle = await app.resolve(root, 'Later.didsa');
      net.stores[_old] = other;
      await expectLater(app.readFile(handle!), throwsA(isA<StorageException>().having((e) => e.message, 'message', contains('Another storage answers'))));
      expect(await cached(root, 'Later.didsa'), isNull);
    });

    test('Take theirs takes nothing from it, and mine stays', () async {
      final (:app, :root) = await opened();
      store.write('Gearbox', 'Clash.didsa', _bytes('theirs'));
      await expectLater(app.writeFile(root, 'Clash.didsa', _bytes('mine')), throwsA(isA<SyncConflictException>()));
      for (final missing in [false, true]) {
        if (missing) net.intercept = (_, path) => path.contains('/files/') ? http.Response('{"error":"not_found","detail":"no such file"}', 404) : null;
        net.stores[_old] = other;
        await expectLater(app.resolveConflicts(root, {'Clash.didsa': ConflictChoice.takeTheirs}), throwsA(isA<StorageException>()), reason: '$missing');
        expect(await read(app, root, 'Clash.didsa'), 'mine');
        expect((await app.conflicts(root)).length, 1);
      }
    });

    // It takes the address over right after the k-th request that is not a /health. So whatever is kept or sent next must have been asked about.
    for (var k = 1; k <= 8; k++) {
      test('that takes over in the middle of a sync, after request $k: nothing goes there and nothing is kept from it', () async {
        final (:app, :root) = await opened();
        await writeOffline(app, root, 'Part.didsa', 'edit');
        await writeOffline(app, root, 'New.didsa', 'new');
        // A copy the session has not read, which a sync brings level.
        final second = newApp();
        store.write('Gearbox', 'Clash.didsa', _bytes('v2'));
        var asked = 0;
        net.intercept = (address, path) {
          if (asked >= k) net.stores[_old] = other;
          if (path != '/health') asked++;
          return null;
        };
        await second.sync(root);
        final tookOver = net.stores[_old] == other;
        expect({for (final path in other.livePaths('Gearbox')) path: utf8.decode(other.bytesOf('Gearbox', path)!)},
            {for (final path in ['Part.didsa', 'Clash.didsa']) path: '$path, other store'});
        expect(await cached(root, 'Clash.didsa'), anyOf('Clash.didsa, first store', 'v2'));
        if (k <= 5) expect(tookOver, isTrue, reason: 'or this tests nothing');

        net.intercept = null;
        net.stores[_old] = store;
        await second.sync(root);
        await second.sync(root);
        expect([for (final path in ['Part.didsa', 'New.didsa']) store.historyLength('Gearbox', path)], [2, 1]);
        expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'edit');
        expect(await cached(root, 'Clash.didsa'), 'v2');
      });
    }

    test('after "Save and check" the new one is used under a name of its own, and what was unsent is offered to it', () async {
      final (:app, :root) = await opened();
      net.stores[_old] = other;
      await app.writeFile(root, 'Part.didsa', _bytes('edit'));
      await type(_old);
      await restart();
      final again = newApp();
      expect(again.rootFor('Gearbox').serverUrl, isNot(_old));
      expect(await read(again, again.rootFor('Gearbox'), 'Part.didsa'), 'Part.didsa, other store');
      expect(await mover.leftBehind(), {_old: {'Gearbox'}});
      expectOtherUntouched();
    });

    test('a store that gives no ID, or never gave one and whose /health does not work, is used as before', () async {
      store.storeId = null;
      final (:app, :root) = await opened();
      await app.writeFile(root, 'Part.didsa', _bytes('two'));
      net.intercept = (_, path) => path == '/health' ? http.Response('{"detail":"broken"}', 500) : null;
      await app.writeFile(root, 'Part.didsa', _bytes('three'));
      expect(store.historyLength('Gearbox', 'Part.didsa'), 3);
    });

    test('one whose ID is known and that cannot say it now: the save waits', () async {
      final (:app, :root) = await opened();
      for (final (status, body) in [(500, '{"detail":"broken"}'), (404, '{"detail":"Not Found"}'), (502, ''), (400, '{"detail":"Bad Host"}'), (200, '<html>Sign in to the Wi-Fi</html>')]) {
        net.intercept = (_, path) => path == '/health' ? http.Response(body, status) : null;
        try {
          await app.writeFile(root, 'Part.didsa', _bytes('edit'));
        } on StorageException {
          // Said, and kept.
        }
        expect(store.historyLength('Gearbox', 'Part.didsa'), 1, reason: '$status');
        expect((await SyncStore(directory: Directory('${temp.path}/sync')).load(root)).queue.keys, ['Part.didsa'], reason: '$status: kept');
      }
      net.intercept = null;
      expect((await app.sync(root)).sent, ['Part.didsa']);
    });
  });

  group('the front door answers for a store that is stopped or switched off', () {
    for (final (status, body) in [(502, ''), (404, 'Switched off on this server (DIDSA_STORAGE in .env).'), (530, '<html>error 1033</html>')]) {
      test('$status is no answer of the store: the project opens from its copies, and a save waits', () async {
        store.write('Gearbox', 'Part.didsa', _bytes('one'));
        final first = newApp();
        final root = first.rootFor('Gearbox');
        await read(first, root, 'Part.didsa');
        await moveTo(_new);
        store.write('Gearbox', 'Part.didsa', _bytes('theirs'));
        await expectLater(first.writeFile(root, 'Part.didsa', _bytes('mine')), throwsA(isA<SyncConflictException>()));

        net.intercept = (_, __) => http.Response(body, status);
        await expectLater(first.resolveConflicts(root, {'Part.didsa': ConflictChoice.takeTheirs}), throwsA(isA<StoreOfflineException>()));
        final app = newApp();
        app.beginSession(root);
        expect(await app.listFiles(root), ['Part.didsa']);
        expect(await read(app, root, 'Part.didsa'), 'mine');
        await app.writeFile(root, 'New.didsa', _bytes('new'));
        expect((await app.sync(root)).reachable, isFalse);
        final summary = app.statusOf(root).value;
        expect(summary.online, isFalse);
        expect(summary.problems, isEmpty);

        net.intercept = null;
        await app.resolveConflicts(root, {'Part.didsa': ConflictChoice.keepMine});
        expect((await app.sync(root)).sent, unorderedEquals(['Part.didsa', 'New.didsa']));
        expect(utf8.decode(store.bytesOf('Gearbox', 'Part.didsa')!), 'mine');
      });
    }
  });

  test("a page that is not the store's is no answer: the files stay listed, and none is replaced by it", () async {
    store.write('Gearbox', 'Part.didsa', _bytes('one'));
    final app = newApp();
    final root = app.rootFor('Gearbox');
    await read(app, root, 'Part.didsa');
    net.intercept = (_, __) => http.Response('<html>Sign in to the Wi-Fi</html>', 200);
    final again = newApp();
    expect(await again.listFiles(root), ['Part.didsa']);
    expect(await read(again, root, 'Part.didsa'), 'one');
    expect((await again.sync(root)).reachable, isFalse);
  });

  group('the key of the storage', () {
    test("on another machine is not sent to the server's own address to find out", () async {
      net.stores
        ..clear()
        ..addAll({'http://nas:8200': store, _new: FakeProjectStore(apiKey: 'server-key')});
      await install({'server_url': 'http://pi:8000', 'api_key': 'server-key', 'project_store_url': 'http://nas:8200', 'project_store_api_key': 'store-key'});
      expect(await offer(), _new);
      expect(await refusal(_new), contains('is another one'));
      expect(net.keysSentTo(_new).toSet(), {'server-key'});
      expect((ApiConfig.storeUrl, ApiConfig.effectiveStoreApiKey), ('http://nas:8200', 'store-key'));
    });

    test('proved to be the same through another host name: the server key opens it from then on', () async {
      final one = FakeProjectStore(apiKey: 'server-key')..createProject('Gearbox');
      net.stores
        ..clear()
        ..addAll({'http://nas:8200': one, _new: one});
      await install({'server_url': 'http://pi:8000', 'api_key': 'server-key', 'project_store_url': 'http://nas:8200', 'project_store_api_key': 'server-key'});
      await moveTo(_new);
      await restart();
      expect((ApiConfig.storeUrl, ApiConfig.storeName, ApiConfig.storeApiKey, ApiConfig.effectiveStoreApiKey), (_new, 'http://nas:8200', '', 'server-key'));
      expect((await newApp().listProjects()).length, 1);
    });
  });

  group('an app that never moves', () {
    test('keeps its project key, and learning the ID changes no other setting', () async {
      final settings = Map.of(disk.values);
      final root = newApp().rootFor('Gearbox');
      expect(root.persistedKey, 'server:$_old|Gearbox');
      expect(await offer(), _new);
      expect(Map.of(disk.values)..remove('flutter.project_store_names'), settings);
      expect(newApp().rootFor('Gearbox').persistedKey, root.persistedKey);
      final writes = disk.writes;
      await offer();
      expect(disk.writes, writes, reason: 'an ID already known is not written again');
    });

    test('a store made anew at the same address: the old one is not forgotten by itself, and "Save and check" settles it', () async {
      final first = store.storeId!;
      await offer();
      net.stores[_old] = FakeProjectStore()..createProject('Gearbox');
      expect(await isUnsettled(), isTrue);
      expect((ApiConfig.storeName, ApiConfig.storeIdOf(_old)), (_old, first));
      expect(await refusal(_new), contains('Save and check'));
      final second = net.stores[_old]!.storeId!;
      expect((await type(_old))!.note, contains('Another storage answers'));
      expect((ApiConfig.storeUrl, ApiConfig.storeName, ApiConfig.storeIdOf(_old)), (_old, '$_old#$second', first));
      expect(newApp().rootFor('Gearbox').serverUrl, isNot(_old), reason: 'its copies and version numbers are not the first one\'s');
      expect(await isUnsettled(), isFalse);
    });

    test('damaged names are ignored', () async {
      for (final damaged in ['{', '[]', '{"at":1,"ids":2}', '{"at":{"$_old":{"name":1}},"ids":{"$_old":[]}}']) {
        await install({'project_store_url': _old, 'project_store_names': damaged});
        expect(ApiConfig.storeName, _old, reason: damaged);
      }
    });
  });

  test('unsent work is found on the disk even when its record is damaged', () async {
    final sync = SyncStore(directory: Directory('${temp.path}/sync'));
    final root = ServerProjectRoot(serverUrl: _old, project: 'Gear|box');
    expect(await sync.unsent(), isEmpty);
    await writeOffline(newApp(), root, 'Part.didsa', 'unsent');
    expect((await sync.unsent()).single.root, root);
    final record = Directory('${temp.path}/sync').listSync(recursive: true).whereType<File>().singleWhere((f) => f.path.endsWith('sync.json'));
    record.writeAsStringSync('{"queue": [');
    final found = (await sync.unsent()).single;
    expect((found.root, sync.isOf(found, root)), (null, true));
  });

  testWidgets('the Storage screen lists unsent changes for another storage, and sends them only after a yes', (tester) async {
    await tester.binding.setSurfaceSize(const Size(500, 1800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final sync = InMemorySyncStore();
    final app = RemoteStorageService(httpClient: net.client, syncStore: sync, fileCache: InMemoryFileCache(), treeTtl: Duration.zero);
    await ApiConfig.saveStore(storeUrl: 'http://gone', storeApiKey: 'store-key');
    await app.writeFile(app.rootFor('Gearbox'), 'Part.didsa', _bytes('unsent'));
    await ApiConfig.saveStore(storeUrl: _old, storeApiKey: 'store-key');
    RemoteStorageService.namesInUse.clear();
    Future<void> settle() async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await tester.pumpWidget(MaterialApp(home: StorageScreen(httpClient: net.client, syncStore: sync)));
    await settle();
    expect(find.textContaining('for storage first used at http://gone: Gearbox'), findsOneWidget);
    for (final (answer, left) in [('cancel', findsOneWidget), ('yes', findsNothing)]) {
      await tester.tap(find.byKey(const ValueKey('store-take-over-http://gone')));
      await settle();
      expect(find.textContaining('never learnt which storage that was'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('same-store-$answer')));
      await settle();
      expect(find.byKey(const ValueKey('store-left-behind-http://gone')), left);
    }
    expect(ApiConfig.storeName, _old);
    expect((await sync.load(app.rootFor('Gearbox'))).queue.keys, ['Part.didsa']);
  });

  testWidgets('a setting that cannot be saved is said, and the Storage screen can still be left', (tester) async {
    await tester.binding.setSurfaceSize(const Size(500, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: StorageScreen(httpClient: net.client, syncStore: InMemorySyncStore())));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    disk.writesLeft = 0;
    await tester.tap(find.byKey(const ValueKey('use-servers-address')));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.textContaining('This could not be saved'), findsOneWidget);
    expect(tester.widget<PopScope>(find.byWidgetPredicate((w) => w is PopScope).last).canPop, isTrue);
  });
}
