// "One server" with BOTH APPS on one REAL stack (brief R1): DIDSA CAD's own storage code here, and DIDSA VR's app, headless, started by this test
// (tests/e2e_both_apps.gd there). Both know the store at its old port and hold unsent changes, one file changed in both. One moves to the one
// address, then the other, in both orders; then the headset pairs again with a code made as Connect a VR headset makes it. Nothing may be lost,
// and nothing sent twice.
//
//   docker compose up -d --build                    # .env.example with a key, DIDSA_STORAGE and DIDSA_SESSIONS on
//   DIDSA_LIVE_SERVER=http://172.17.0.1:8000 DIDSA_LIVE_SERVER_KEY=<key> DIDSA_VR_DIR=<DIDSA-VR checkout> GODOT=<Godot 4> \
//     flutter test test/live/both_apps_live_test.dart
//
// The address must be a private one that is not this machine's own name (a pairing code may not say localhost). DIDSA_LIVE_STORE_KEY: when the
// store has a key of its own. Skipped unless all of them are set; NOT run by CI, which has Flutter and Godot in different repositories.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/server_extras.dart';
import 'package:didsa_cad_client/storage/server/remote_storage_service.dart';
import 'package:didsa_cad_client/storage/server/sync_conflicts.dart';
import 'package:didsa_cad_client/storage/server/store_client.dart';
import 'package:didsa_cad_client/storage/server/store_mover.dart';
import 'package:didsa_cad_client/storage/server/sync_state.dart';
import 'package:didsa_cad_client/storage/project_root.dart';
import 'package:didsa_cad_client/vr_pairing/headset_pairing.dart';

import '../support/in_memory_stores.dart';

final Map<String, String> _env = Platform.environment;
final String? _server = _env['DIDSA_LIVE_SERVER'];
final String _key = _env['DIDSA_LIVE_SERVER_KEY'] ?? '';
final String _ownStoreKey = _env['DIDSA_LIVE_STORE_KEY'] ?? '';
final String _storeKey = _ownStoreKey.isEmpty ? _key : _ownStoreKey;
final String _old = Uri.parse(_server ?? 'http://none').replace(port: 8200).toString();
final String _new = '$_server/store';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// DIDSA VR, told what to do through files in [_dir].
class _Headset {
  _Headset(this._dir);

  final Directory _dir;
  late final Process _process;
  final StringBuffer _log = StringBuffer();
  bool _gone = false;
  int _next = 0;

  Future<void> launch() async {
    _process = await Process.start(_env['GODOT']!, ['--headless', '--path', '.', '--script', 'res://tests/e2e_both_apps.gd'],
        workingDirectory: _env['DIDSA_VR_DIR'], environment: {'DIDSA_BOTH_DIR': _dir.path});
    _process.stdout.transform(utf8.decoder).listen(_log.write);
    _process.stderr.transform(utf8.decoder).listen(_log.write);
    _process.exitCode.then((_) => _gone = true);
  }

  Future<Map<String, dynamic>> tell(String what, [Map<String, Object?> more = const {}]) async {
    final n = _next++;
    final part = File('${_dir.path}/tell-$n')..writeAsStringSync(jsonEncode({'do': what, ...more}));
    part.renameSync('${_dir.path}/in-$n.json');
    final out = File('${_dir.path}/out-$n.json');
    for (var i = 0; !out.existsSync(); i++) {
      if (_gone || i > 900) fail('the headset did not answer "$what":\n$_log');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return jsonDecode(out.readAsStringSync()) as Map<String, dynamic>;
  }

  Future<void> close() async {
    if (!_gone) await tell('quit');
    await _process.exitCode.timeout(const Duration(seconds: 20), onTimeout: () {
      _process.kill();
      return -1;
    });
  }
}

/// DIDSA CAD: the app's storage code over the real network, with a connection that can be cut.
class _App extends http.BaseClient {
  final http.Client _inner = http.Client();
  final InMemorySyncStore syncStore = InMemorySyncStore();
  late final RemoteStorageService storage =
      RemoteStorageService(httpClient: this, syncStore: syncStore, fileCache: InMemoryFileCache(), treeTtl: Duration.zero);
  bool cut = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (cut) throw const SocketException('cut');
    return _inner.send(request);
  }

  Future<void> setUpAtOldPort() async {
    SharedPreferences.setMockInitialValues({'project_store_url': _old, 'project_store_api_key': _storeKey});
    await ApiConfig.load();
    final response = await _inner.get(Uri.parse('$_server/health'), headers: {'X-API-Key': _key});
    expect(response.statusCode, 200, reason: response.body);
    await ApiConfig.save(baseUrl: _server!, apiKey: _key);
    await ApiConfig.adoptExtras(ServerExtrasHealth.parse(response.body));
    expect(ApiConfig.storeUrl, _old, reason: 'what is saved wins');
  }

  Future<void> move() async {
    final mover = StoreMover(syncStore: syncStore);
    expect((await mover.look()).offer, _new);
    final check = await mover.checkMove(_new);
    expect((check as MoveAllowed).question, isNull);
    await mover.move(check);
    expect(ApiConfig.storeUrl, _new);
  }

  Future<List<String>> waiting(ServerProjectRoot root) async => (await syncStore.load(root)).queue.keys.toList();

  /// The code Connect a VR headset shows (headset_pairing_screen.dart builds it from the same three functions).
  String pairingCode() {
    final url = ApiConfig.storeUrl;
    final inCode = extraGoesInCode(
        url: url, ownKey: ApiConfig.storeApiKey, found: ApiConfig.isFound(ServerExtra.store, url), serverUrl: ApiConfig.baseUrl);
    return HeadsetPairing.payload(
        name: 'Both', baseUrl: ApiConfig.baseUrl, apiKey: _key, storeUrl: inCode ? url : null, storeApiKey: ApiConfig.effectiveStoreApiKey);
  }
}

enum _Order { cadFirst, headsetFirst, headsetPairedInstead }

void main() {
  final missing = ['DIDSA_LIVE_SERVER', 'DIDSA_VR_DIR', 'GODOT'].where((name) => _env[name] == null);
  final skip = missing.isEmpty ? null : '${missing.join(', ')} not set';
  setUp(RemoteStorageService.namesInUse.clear);

  for (final order in _Order.values) {
    test('both apps move with unsent changes, ${order.name}', () async {
      final project = 'Both ${order.name} ${DateTime.now().millisecondsSinceEpoch}';
      final temp = Directory.systemTemp.createTempSync('both_apps');
      final headset = _Headset(temp);
      final app = _App();
      addTearDown(() async {
        await headset.close();
        app._inner.close();
        temp.deleteSync(recursive: true);
      });

      // Both on port 8200, with the same project.
      await app.setUpAtOldPort();
      final root = await app.storage.createProject(project);
      await app.storage.writeFile(root, 'Kept.txt', _bytes('kept'));
      await app.storage.writeFile(root, 'Shared.txt', _bytes('first'));
      expect(await app.waiting(root), isEmpty);
      await headset.launch();
      var there = await headset.tell('start', {'project': project, 'url': _server, 'key': _key, 'store_url': _old, 'store_key': _storeKey});
      expect((there['store_url'], (there['queue'] as List).length), (_old, 0));
      final mirror = there['mirror'];

      // Unsent changes in each, and one file changed in both.
      app.cut = true;
      await app.storage.writeFile(root, 'From CAD.txt', _bytes('made in CAD'));
      await app.storage.writeFile(root, 'Shared.txt', _bytes('CAD version'));
      app.cut = false;
      expect(await app.waiting(root), unorderedEquals(['From CAD.txt', 'Shared.txt']));
      there = await headset.tell('write', {'files': {'From headset.txt': 'made in VR', 'Shared.txt': 'VR version'}});
      expect(there['queue'], unorderedEquals(['From headset.txt', 'Shared.txt']));

      Future<void> cadMoves() async {
        await app.move();
        expect(app.storage.rootFor(project), root, reason: 'the project is still known by the same name');
        expect(await app.waiting(root), unorderedEquals(['From CAD.txt', 'Shared.txt']));
      }

      Future<void> headsetMoves() async {
        there = order == _Order.headsetPairedInstead ? await headset.tell('pair', {'code': app.pairingCode()}) : await headset.tell('move');
        expect(there['question'], '');
        // A code without the storage's address leaves the headset where it is, which goes on working: both addresses are one store.
        final stays = order == _Order.headsetPairedInstead && _ownStoreKey.isEmpty;
        expect(there['store_url'], stays ? _old : _new, reason: '$there');
        expect(there['mirror'], mirror, reason: 'the same folder of local copies');
      }

      Future<void> cadSends({required bool second}) async {
        var report = await app.storage.sync(root);
        if (second) {
          expect((await app.storage.conflicts(root)).map((c) => c.path), ['Shared.txt'], reason: 'the other app changed it: asked, never overwritten');
          await app.storage.resolveConflicts(root, {'Shared.txt': ConflictChoice.keepMine});
          report = await app.storage.sync(root);
        }
        expect(report.error, isNull);
        expect(await app.waiting(root), isEmpty);
      }

      Future<void> headsetSends({required bool second}) async {
        there = await headset.tell('sync');
        if (second) {
          expect(there['conflicts'], ['Shared.txt'], reason: 'the other app changed it: asked, never overwritten');
          await headset.tell('resolve', {'choices': {'Shared.txt': 'keep_mine'}});
          there = await headset.tell('sync');
        }
        expect((there['error'], (there['queue'] as List).length, there['problems']), ('', 0, 0), reason: '$there');
      }

      if (order == _Order.headsetFirst) {
        await headsetMoves();
        await headsetSends(second: false);
        await cadMoves();
        await cadSends(second: true);
      } else {
        await cadMoves();
        await cadSends(second: false);
        await headsetMoves();
        await headsetSends(second: true);
      }

      // The headset pairs again with the code from DIDSA CAD, with one more change not sent yet, and is started again.
      await headset.tell('write', {'files': {'After.txt': 'made before pairing again'}});
      there = await headset.tell('pair', {'code': app.pairingCode()});
      expect((there['accepted'], there['question'], there['mirror']), (true, '', mirror));
      await headset.tell('sync');
      there = await headset.tell('restart');
      there = await headset.tell('sync');
      expect(((there['queue'] as List).length, there['elsewhere'], there['mirror']), (0, 0, mirror), reason: '$there');

      // What everyone sees: each change once, whichever address is asked.
      final shared = order == _Order.headsetFirst ? 'CAD version' : 'VR version';
      final wanted = {
        'Kept.txt': 'kept',
        'From CAD.txt': 'made in CAD',
        'From headset.txt': 'made in VR',
        'After.txt': 'made before pairing again',
        'Shared.txt': shared,
      };
      for (final address in [_old, _new]) {
        final tree = await StoreClient(StoreSettings(url: address, apiKey: _storeKey, deviceName: 'Check')).tree(project);
        expect({for (final file in tree.files) file.path: file.version}, {for (final path in wanted.keys) path: path == 'Shared.txt' ? 3 : 1}, reason: address);
      }
      there = await headset.tell('read');
      expect(there['files'], wanted);
      expect((await app.storage.sync(root)).error, isNull);
      for (final path in wanted.keys) {
        expect(utf8.decode(await app.storage.readFile((await app.storage.resolve(root, path))!)), wanted[path], reason: path);
      }
    }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));
  }
}
