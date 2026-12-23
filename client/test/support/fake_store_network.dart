// Several fake stores behind addresses, and a server with a front door, for the tests of moving to another address of the same store.
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'fake_project_store.dart';

class FakeStoreNetwork {
  FakeStoreNetwork({this.server = 'http://pi:8000', this.serverKey = 'server-key'});

  /// The CAD server's address: its `/health` lists [services].
  final String server;
  final String serverKey;
  Map<String, String>? services = {'store': '/store'};

  /// Address (no trailing slash) to the store it reaches. The longest match wins, so `http://pi:8000/store` is not the server.
  final Map<String, FakeProjectStore> stores = {};

  /// Addresses that do not answer.
  final Set<String> down = {};

  /// Answers instead of the store at the address, when it returns something.
  http.Response? Function(String address, String path)? intercept;

  /// Every request: the address it went to, the path there, and the key it carried.
  final List<({String address, String method, String path, String? key})> requests = [];

  Iterable<String?> keysSentTo(String address) => requests.where((r) => r.address == address).map((r) => r.key);

  late final MockClient client = MockClient((request) async {
    final url = request.url.toString();
    final key = request.headers['X-API-Key'];
    final address = (stores.keys.where((a) => url.startsWith('$a/')).toList()..sort((a, b) => b.length.compareTo(a.length))).firstOrNull;
    if (address != null) {
      final rest = url.substring(address.length);
      requests.add((address: address, method: request.method, path: rest, key: key));
      if (down.contains(address)) throw const SocketException('Connection refused');
      final instead = intercept?.call(address, rest);
      if (instead != null) return instead;
      final inner = http.Request(request.method, Uri.parse('http://store$rest'))
        ..headers.addAll(request.headers)
        ..bodyBytes = request.bodyBytes;
      return http.Response.fromStream(await stores[address]!.client.send(inner));
    }
    requests.add((address: Uri.parse(url).origin, method: request.method, path: request.url.path, key: key));
    if (url == '$server/health' && !down.contains(server)) {
      if (key != serverKey) return http.Response('{}', 401);
      return http.Response(jsonEncode({'status': 'ok', if (services != null) 'services': services}), 200);
    }
    throw const SocketException('No such host');
  });
}
