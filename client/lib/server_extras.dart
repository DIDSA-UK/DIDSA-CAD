/// The server's extras (cloud storage, live sessions, the VR browser): where each one is and which key may be sent to it.
///
/// The rules are `docs/slicer-worker-briefs.md`, "How an app finds the extras", shared with DIDSA VR; what the server answers is
/// `docs/one-server-scope.md` section 4, "As built". No widgets and no settings in here: everything that needs one of these rules calls this.
library;

import 'dart:convert';

enum ServerExtra {
  /// The project store: cloud storage.
  store('store', oldField: 'project_store', webSocket: false),

  /// The session hub: live sessions.
  sessions('sessions', oldField: 'session_hub', webSocket: true),

  /// The browser relay: web pages in VR.
  browser('browser', oldField: null, webSocket: true);

  const ServerExtra(this.serviceName, {required this.oldField, required this.webSocket});

  /// Its name in `/health`'s `services`.
  final String serviceName;

  /// The `/health` field that gave its complete address before `services`, if it had one.
  final String? oldField;

  /// Reached at a `ws://` / `wss://` address.
  final bool webSocket;
}

/// What a server's `GET /health` says about its extras.
class ServerExtrasHealth {
  const ServerExtrasHealth({this.listsServices = false, this.listed = const {}, this.paths = const {}, this.fullAddresses = const {}});

  /// The answer has `services` at all: without it the server is an older one and nothing changes (rule 6).
  final bool listsServices;

  /// The extras `services` names, whether or not the path given is usable.
  final Set<ServerExtra> listed;

  /// The usable paths: `/` then letters, digits, dashes or underscores (rule 4).
  final Map<ServerExtra, String> paths;

  /// The complete addresses of the old `project_store` / `session_hub` fields.
  final Map<ServerExtra, String> fullAddresses;

  static final RegExp _path = RegExp(r'^/[A-Za-z0-9_-]+$');

  /// Reads a `/health` body. Anything that is not the JSON expected (a proxy's page, an odd value) is ignored, never thrown.
  static ServerExtrasHealth parse(String body) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return const ServerExtrasHealth();
    }
    if (decoded is! Map) return const ServerExtrasHealth();
    final services = decoded['services'];
    final listed = <ServerExtra>{};
    final paths = <ServerExtra, String>{};
    final full = <ServerExtra, String>{};
    for (final extra in ServerExtra.values) {
      if (services is Map && services.containsKey(extra.serviceName)) {
        listed.add(extra);
        final path = services[extra.serviceName];
        if (path is String && _path.hasMatch(path)) paths[extra] = path;
      }
      final address = extra.oldField == null ? null : decoded[extra.oldField];
      if (address is String && originOf(address) != null) full[extra] = address.trim();
    }
    return ServerExtrasHealth(listsServices: services is Map, listed: listed, paths: paths, fullAddresses: full);
  }

  /// Where the server says [extra] is, for an app that reaches the server at [serverUrl] (rule 2): the server's own address plus the path,
  /// as `ws` / `wss` for the relay and hub, because the server's key opens it there; the old complete address when the server lists no path,
  /// or when it is at the server's own scheme, host and port too. Null: it does not say.
  String? addressOf(ServerExtra extra, String serverUrl) {
    final full = fullAddresses[extra];
    final own = ownAddressOf(extra, serverUrl);
    return full != null && (own == null || isAtServersOrigin(full, serverUrl)) ? withoutTrailingSlash(full) : own;
  }

  /// [extra] at the server's own address: [serverUrl] plus the path in `services`. Null when the server does not list it there.
  String? ownAddressOf(ServerExtra extra, String serverUrl) {
    final path = paths[extra];
    if (path == null) return null;
    var base = withoutTrailingSlash(serverUrl);
    if (extra.webSocket) {
      final scheme = RegExp(r'^http(s?)://', caseSensitive: false).firstMatch(base);
      if (scheme == null) return null;
      base = 'ws${scheme.group(1)!.toLowerCase()}://${base.substring(scheme.end)}';
    }
    return '$base$path';
  }
}

String withoutTrailingSlash(String url) => url.trim().replaceAll(RegExp(r'/+$'), '');

/// Scheme, host and port of [url], `ws` counting as `http` and `wss` as `https`; null for anything that is not one of the four.
String? originOf(String url) {
  final uri = Uri.tryParse(url.trim().replaceFirstMapped(RegExp(r'^ws(s?)://', caseSensitive: false), (m) => 'http${m[1]!.toLowerCase()}://'));
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) return null;
  // [Uri.host] is what the request is sent to, so a user name in the address (`http://pi:8000@elsewhere`) cannot pass for the server.
  return '${uri.scheme}://${uri.host.toLowerCase()}:${uri.port}';
}

/// [url] is at the server's own scheme, host and port: the only place the server's key may go (rule 3).
bool isAtServersOrigin(String url, String serverUrl) {
  final server = originOf(serverUrl);
  return server != null && originOf(url) == server;
}

/// The key to send to an extra at [url] (rule 3): its own when one is saved, else the server's when the extra is at the server's own
/// scheme, host and port, else the key of a server used before when the extra is at that one's ([previousKeys], origin to key), else
/// none. **A server's key is never sent anywhere but that server's own scheme, host and port.**
String keyForExtra({
  required String url,
  required String ownKey,
  required String serverUrl,
  required String serverKey,
  Map<String, String> previousKeys = const {},
}) {
  if (ownKey.trim().isNotEmpty) return ownKey.trim();
  if (url.trim().isEmpty) return '';
  if (isAtServersOrigin(url, serverUrl)) return serverKey.trim();
  return (previousKeys[originOf(url)] ?? '').trim();
}

/// The key to save for an extra at [url] as its own: none without an address (it would go to whatever address comes next), and none when it
/// is the server's own key at the server's own address, which is sent there anyway ([keyForExtra]). Saved as the extra's own, that one would
/// go on being sent after the server's key was changed.
String ownKeyToSave({required String url, required String key, required String serverUrl, required String serverKey}) =>
    url.trim().isEmpty || (key.trim() == serverKey.trim() && isAtServersOrigin(url, serverUrl)) ? '' : key.trim();

/// Rule 7: whether an extra's address and key go into the headset pairing code. A headset given the server's address and key finds an
/// extra of that server by itself, so one goes in only when it was typed by hand ([found] false, or a key of its own) or is elsewhere.
bool extraGoesInCode({required String url, required String ownKey, required bool found, required String serverUrl}) =>
    url.trim().isNotEmpty && (!found || ownKey.trim().isNotEmpty || !isAtServersOrigin(url, serverUrl));
