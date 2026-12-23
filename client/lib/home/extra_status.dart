/// The Server screen's line for each extra after Connect: on or off, and what this app will actually do about it.
library;

import 'package:http/http.dart' as http;

import '../config.dart';
import '../server_extras.dart';

class ExtraStatus {
  const ExtraStatus(this.extra, this.text);

  final ServerExtra extra;
  final String text;
}

const Map<ServerExtra, String> _names = {
  ServerExtra.store: 'Storage',
  ServerExtra.sessions: 'Live sessions',
  ServerExtra.browser: 'VR browser',
};

const Map<ServerExtra, String> _whereToType = {
  ServerExtra.store: 'Storage > Advanced',
  ServerExtra.sessions: 'Connect a VR headset > Advanced',
  ServerExtra.browser: 'Connect a VR headset > Advanced',
};

/// One line each, for a server that lists its extras. Call after [ApiConfig.save] and [ApiConfig.adoptExtras]. Storage and live sessions
/// are asked once, with the key that would be sent, so a key of their own is said here rather than found out later; the VR browser's
/// health answer takes no key, so it is not asked.
Future<List<ExtraStatus>> describeExtras(
  ServerExtrasHealth health, {
  required String serverUrl,
  required http.Client client,
  Duration timeout = const Duration(seconds: 6),
}) {
  return Future.wait([
    for (final extra in ServerExtra.values) _describe(extra, health, serverUrl: serverUrl, client: client, timeout: timeout),
  ]);
}

Future<ExtraStatus> _describe(
  ServerExtra extra,
  ServerExtrasHealth health, {
  required String serverUrl,
  required http.Client client,
  required Duration timeout,
}) async {
  final name = _names[extra]!;
  final offered = health.addressOf(extra, serverUrl);
  final saved = withoutTrailingSlash(ApiConfig.urlOf(extra));
  ExtraStatus line(String text) => ExtraStatus(extra, '$name: $text');

  if (offered == null) {
    // A saved address elsewhere is still used, whatever this server has.
    return line(saved.isEmpty || isAtServersOrigin(saved, serverUrl) ? 'off on this server' : 'off on this server. This app still uses $saved');
  }
  if (saved.toLowerCase() != offered.toLowerCase()) {
    if (ApiConfig.keyOf(extra).isEmpty) {
      return line('on at $offered, but this app has $saved, with no key for it: type the key under ${_whereToType[extra]}, or clear that '
          'address there and connect again');
    }
    final canMove = extra == ServerExtra.store && health.ownAddressOf(extra, serverUrl) != null;
    return line("on. This app keeps using $saved${canMove ? '. To use the server\'s own address, go to Storage' : ''}");
  }
  final key = ApiConfig.keyOf(extra);
  if (key.isEmpty) return line('on, at another address, so it needs its own key: type it under ${_whereToType[extra]}');
  if (extra == ServerExtra.browser) return line('on');

  final httpAddress = offered.replaceFirstMapped(RegExp(r'^ws(s?)://', caseSensitive: false), (m) => 'http${m[1]}://');
  try {
    final response = await client.get(Uri.parse('$httpAddress/health'), headers: {'X-API-Key': key}).timeout(timeout);
    if (response.statusCode == 401 || response.statusCode == 403) {
      return line('on, but it has a key of its own: type it under ${_whereToType[extra]}');
    }
    if (response.statusCode >= 200 && response.statusCode < 300) return line('on');
    return line('on, but not answering just now');
  } catch (_) {
    return line('on, but not answering just now');
  }
}
