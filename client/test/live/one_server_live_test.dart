// "One server" (briefs H1 and H3) against the REAL stack (`docker compose`, storage on): the health answer, what ApiConfig saves from it, the
// line the Server screen shows, and storage used through the front door and on its old port 8200.
//
//   cp .env.example .env   # set CAD_API_KEY, remove the # from DIDSA_STORAGE and DIDSA_SESSIONS
//   docker compose up -d --build
//   DIDSA_LIVE_SERVER=http://127.0.0.1:8000 DIDSA_LIVE_SERVER_KEY=<key> flutter test test/live/one_server_live_test.dart
//
// Skipped when DIDSA_LIVE_SERVER is not set. CI runs it (`.github/workflows/client-one-server-e2e.yml`). A plain `test()` on purpose: the widget
// binding blocks real HTTP.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/home/extra_status.dart';
import 'package:didsa_cad_client/server_extras.dart';
import 'package:didsa_cad_client/storage/project_root.dart';
import 'package:didsa_cad_client/storage/server/remote_storage_service.dart';
import 'package:didsa_cad_client/storage/server/store_client.dart';
import 'package:didsa_cad_client/storage/server/store_mover.dart';

import '../support/in_memory_stores.dart';

final String? _server = Platform.environment['DIDSA_LIVE_SERVER'];
final String _key = Platform.environment['DIDSA_LIVE_SERVER_KEY'] ?? '';

RemoteStorageService _service() => RemoteStorageService(syncStore: InMemorySyncStore(), fileCache: InMemoryFileCache(), treeTtl: Duration.zero);

Future<String> _read(ServerProjectRoot root, String path) async {
  final service = _service();
  return utf8.decode(await service.readFile((await service.resolve(root, path))!));
}

/// What the Server screen's Connect does.
Future<Map<ServerExtra, String>> _connect(http.Client client) async {
  final url = _server!;
  final response = await client.get(Uri.parse('$url/health'), headers: {'X-API-Key': _key});
  expect(response.statusCode, 200, reason: response.body);
  await ApiConfig.save(baseUrl: url, apiKey: _key);
  final health = ServerExtrasHealth.parse(response.body);
  await ApiConfig.adoptExtras(health);
  expect(health.listsServices, isTrue);
  return {for (final line in await describeExtras(health, serverUrl: url, client: client)) line.extra: line.text};
}

void main() {
  final skip = _server == null ? 'DIDSA_LIVE_SERVER is not set' : null;
  final stamp = DateTime.now().millisecondsSinceEpoch;
  setUp(RemoteStorageService.namesInUse.clear); // each test is the app started anew

  test('a fresh app reaches storage with one address and one key', () async {
    SharedPreferences.setMockInitialValues({});
    await ApiConfig.load();
    final client = http.Client();
    addTearDown(client.close);

    final lines = await _connect(client);

    expect(lines[ServerExtra.store], 'Storage: on');
    expect(lines[ServerExtra.sessions], 'Live sessions: on');
    expect(ApiConfig.storeUrl, '$_server/store');
    expect(ApiConfig.storeApiKey, '');
    final service = _service();
    final root = await service.createProject('Fresh $stamp');
    await service.writeFile(root, 'Part.didsa', Uint8List.fromList(utf8.encode('{"fresh":true}')));
    expect(await _read(root, 'Part.didsa'), '{"fresh":true}');
  }, skip: skip);

  test('an app set up for port 8200 still syncs there after connecting to the server', () async {
    final old = Uri.parse(_server!).replace(port: 8200).toString();
    SharedPreferences.setMockInitialValues({'project_store_url': old, 'project_store_api_key': _key});
    await ApiConfig.load();
    final client = http.Client();
    addTearDown(client.close);

    final lines = await _connect(client);

    expect(lines[ServerExtra.store], "Storage: on. This app keeps using $old. To use the server's own address, go to Storage");
    expect(ApiConfig.storeUrl, old);
    final service = _service();
    final root = await service.createProject('Old port $stamp');
    expect(root.serverUrl, old);
    await service.writeFile(root, 'Part.didsa', Uint8List.fromList(utf8.encode('{"port":8200}')));
    expect(await _read(root, 'Part.didsa'), '{"port":8200}');
  }, skip: skip);

  test('an app on port 8200 with unsent changes moves to the one address and sends them, and another app sees them', () async {
    final old = Uri.parse(_server!).replace(port: 8200).toString();
    SharedPreferences.setMockInitialValues({'project_store_url': old, 'project_store_api_key': _key});
    await ApiConfig.load();
    final client = http.Client();
    addTearDown(client.close);
    await _connect(client);

    // The app, whose connection is cut while it saves: a small file, and one that goes up in pieces and stops half way.
    var cut = false;
    var chunks = 0;
    final flaky = _Flaky(client, (request) {
      if (request.url.path.contains('/uploads/') && request.method == 'PUT' && ++chunks > 2) cut = true;
      return cut;
    });
    final syncStore = InMemorySyncStore();
    final app = RemoteStorageService(
      httpClient: flaky, syncStore: syncStore, fileCache: InMemoryFileCache(), treeTtl: Duration.zero, chunkThresholdBytes: 1000, chunkBytes: 1000);
    final root = await app.createProject('Moved $stamp');
    final big = Uint8List.fromList(List.generate(5500, (i) => i % 251));
    await app.writeFile(root, 'Part.didsa', Uint8List.fromList(utf8.encode('{"v":1}')));
    await app.writeFile(root, 'Big.didsa', big);
    expect(cut, isTrue);
    await app.writeFile(root, 'Part.didsa', Uint8List.fromList(utf8.encode('{"v":2}')));
    expect((await syncStore.load(root)).queue.keys, unorderedEquals(['Part.didsa', 'Big.didsa']));
    cut = false;
    chunks = -1000;

    final mover = StoreMover(syncStore: syncStore);
    expect((await mover.look()).offer, '$_server/store');
    final check = await mover.checkMove('$_server/store');
    expect((check as MoveAllowed).question, isNull, reason: 'both addresses answered as the same running store');
    await mover.move(check);
    await ApiConfig.load();

    expect(ApiConfig.storeUrl, '$_server/store');
    expect(app.rootFor('Moved $stamp'), root);
    flaky.seen.clear();
    final report = await app.sync(root);
    expect(report.error, isNull);
    expect(report.sent, unorderedEquals(['Part.didsa', 'Big.didsa']));
    expect(flaky.seen.map((uri) => uri.port).toSet(), {Uri.parse(_server!).port});
    expect(flaky.seen.where((uri) => uri.path.endsWith('/uploads/sessions')), isEmpty, reason: 'the large upload went on where it was');

    // Another app, fresh, at the one address.
    SharedPreferences.setMockInitialValues({});
    await ApiConfig.load();
    await _connect(client);
    final other = _service();
    final seen = other.rootFor('Moved $stamp');
    expect(seen.serverUrl, '$_server/store');
    expect(await _read(seen, 'Part.didsa'), '{"v":2}');
    expect(await other.readFile((await other.resolve(seen, 'Big.didsa'))!), big);
    final tree = await StoreClient(StoreSettings(url: ApiConfig.storeUrl, apiKey: _key, deviceName: 'Check')).tree('Moved $stamp');
    expect({for (final file in tree.files) file.path: file.version}, {'Part.didsa': 2, 'Big.didsa': 1}, reason: 'each sent once');
  }, skip: skip);
}

/// A connection that fails for the requests [cut] picks.
class _Flaky extends http.BaseClient {
  _Flaky(this._inner, this._cut);

  final http.Client _inner;
  final bool Function(http.BaseRequest request) _cut;
  final List<Uri> seen = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    seen.add(request.url);
    if (_cut(request)) throw const SocketException('cut');
    return _inner.send(request);
  }
}
