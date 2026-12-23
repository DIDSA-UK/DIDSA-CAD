/// What the home screen's two status lights show: is the CAD server there, and is cloud storage online.
///
/// A light probe (`GET /health` on each, a few seconds' timeout) at launch, on return to the home screen and every half minute while it
/// is showing. Nothing here changes a setting or starts a sync; it only looks.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../config.dart';
import '../storage/server/store_client.dart';

/// Not set up (grey), reachable (green), set up but not answering (red); [checking] is the first look, shown as grey without greying
/// anything out.
enum ServerLight { notSetUp, checking, connected, unreachable }

/// A local folder only (grey), cloud storage answering (green), set up but not answering or refusing the key (red).
enum StorageLight { localOnly, checking, online, offline }

class HomeStatus {
  const HomeStatus({
    this.server = ServerLight.checking,
    this.storage = StorageLight.checking,
    this.serverDetail = '',
    this.storageDetail = '',
    this.features = const {},
  });

  final ServerLight server;
  final StorageLight storage;

  /// A short line for the tile: the host name, "Not set up", "Can't reach the server".
  final String serverDetail;
  final String storageDetail;

  /// What the server says it can do (`api_features` in its `/health`). Empty with no server, or one too old to say.
  final Set<String> features;

  /// Slices for this app: the Slicer tile's line.
  bool get hasSlicer => server == ServerLight.connected && features.contains('slicer');

  /// CAD tools and the VR headset need a server; while it is still being looked at they stay open.
  bool get serverUsable => server == ServerLight.connected || server == ServerLight.checking;

  @override
  bool operator ==(Object other) =>
      other is HomeStatus &&
      other.server == server &&
      other.storage == storage &&
      other.serverDetail == serverDetail &&
      other.storageDetail == storageDetail &&
      setEquals(other.features, features);

  @override
  int get hashCode => Object.hash(server, storage, serverDetail, storageDetail, Object.hashAllUnordered(features));
}

class HomeStatusController extends ChangeNotifier {
  HomeStatusController({http.Client? httpClient, this.interval = const Duration(seconds: 30), this.timeout = const Duration(seconds: 6)})
      : _http = httpClient;

  final http.Client? _http;
  final Duration interval;
  final Duration timeout;
  Timer? _timer;
  bool _disposed = false;

  HomeStatus _value = const HomeStatus();
  HomeStatus get value => _value;

  /// Looks now, then again every [interval] until [stop] or dispose.
  void start() {
    _timer?.cancel();
    unawaited(refresh());
    _timer = Timer.periodic(interval, (_) => unawaited(refresh()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> refresh() async {
    final (server, storage) = await (_probeServer(), _probeStorage()).wait;
    if (_disposed) return;
    final next = HomeStatus(
      server: server.$1,
      serverDetail: server.$2,
      features: server.$3,
      storage: storage.$1,
      storageDetail: storage.$2,
    );
    if (next != _value) {
      _value = next;
      notifyListeners();
    }
  }

  Future<(ServerLight, String, Set<String>)> _probeServer() async {
    final url = ApiConfig.baseUrl;
    if (!ApiConfig.isConfigured) return (ServerLight.notSetUp, 'Not set up', const <String>{});
    final client = _http ?? http.Client();
    try {
      final response = await client.get(Uri.parse('$url/health'), headers: {'X-API-Key': ApiConfig.apiKey}).timeout(timeout);
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return (ServerLight.connected, '${_host(url)} · connected', _features(response));
      }
      return (ServerLight.unreachable, response.statusCode == 401 ? 'Server refused the key' : "Can't reach the server", const <String>{});
    } catch (_) {
      return (ServerLight.unreachable, "Can't reach the server", const <String>{});
    } finally {
      if (_http == null) client.close();
    }
  }

  static Set<String> _features(http.Response response) {
    try {
      final body = jsonDecode(response.body);
      final listed = body is Map ? body['api_features'] : null;
      return listed is List ? listed.whereType<String>().toSet() : const {};
    } on FormatException {
      return const {};
    }
  }

  Future<(StorageLight, String)> _probeStorage() async {
    if (!ApiConfig.storeConfigured) return (StorageLight.localOnly, 'Local folder');
    final url = ApiConfig.storeUrl;
    final client = StoreClient(
      StoreSettings(url: url, apiKey: ApiConfig.effectiveStoreApiKey, deviceName: ApiConfig.effectiveDeviceName),
      httpClient: _http,
      timeout: timeout,
    );
    try {
      final identity = (await client.health()).identity;
      if (identity != null && !await ApiConfig.rememberStoreId(url, identity.id)) {
        return (StorageLight.online, 'Cloud storage · open Storage to check it');
      }
      return (StorageLight.online, 'Cloud storage · online');
    } on StoreAuthError {
      return (StorageLight.offline, 'Cloud storage refused the key');
    } catch (_) {
      return (StorageLight.offline, 'Cloud storage · offline');
    } finally {
      client.close();
    }
  }

  static String _host(String url) => Uri.tryParse(url)?.host.split('.').first.isNotEmpty == true ? Uri.parse(url).host : url;

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
