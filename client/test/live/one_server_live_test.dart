// "One server" (brief H1) against the REAL stack (`docker compose`, storage on): the health answer, what ApiConfig saves from it, the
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

    expect(lines[ServerExtra.store], 'Storage: on. This app keeps using $old');
    expect(ApiConfig.storeUrl, old);
    final service = _service();
    final root = await service.createProject('Old port $stamp');
    expect(root.serverUrl, old);
    await service.writeFile(root, 'Part.didsa', Uint8List.fromList(utf8.encode('{"port":8200}')));
    expect(await _read(root, 'Part.didsa'), '{"port":8200}');
  }, skip: skip);
}
