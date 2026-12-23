import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import 'server_extras.dart';

/// Single source of truth for backend connection details, per the project
/// brief's instruction not to scatter the base URL/key through the codebase.
///
/// Stage 18 moves these from compile-time `lib/secrets.dart` constants to a
/// runtime [ConnectionScreen]-driven flow backed by `shared_preferences` -
/// [load] populates the in-memory cache the getters below read from (called
/// once at app startup, before any screen that talks to the backend), and
/// [save] persists+applies new values once a health check against them
/// succeeds.
class ApiConfig {
  ApiConfig._();

  static const String serverUrlPrefKey = 'server_url';
  static const String apiKeyPrefKey = 'api_key';
  static const String localApiKeyPrefKey = 'local_api_key';
  static const String localServerOnWifiPrefKey = 'local_server_on_wifi';
  static const String relayUrlPrefKey = 'browser_relay_url';
  static const String relayApiKeyPrefKey = 'browser_relay_api_key';
  static const String hubUrlPrefKey = 'session_hub_url';
  static const String hubApiKeyPrefKey = 'session_hub_api_key';
  static const String storeUrlPrefKey = 'project_store_url';
  static const String storeApiKeyPrefKey = 'project_store_api_key';
  static const String deviceNamePrefKey = 'project_store_device_name';
  static const String cacheLimitMbPrefKey = 'project_store_cache_limit_mb';

  /// For each extra, the address that was found on the server rather than typed: kept beside the saved address, and the two differ
  /// once something else is typed.
  static String foundUrlPrefKey(ServerExtra extra) => '${_urlPrefKey(extra)}_found';

  /// What the app calls the store at each address, and which store each name belongs to ([storeNameOf], [storeIdOf]).
  static const String storeNamesPrefKey = 'project_store_names';

  /// The keys of servers the app has left while an extra still needed them ([previousServerKeys]).
  static const String previousServerKeysPrefKey = 'previous_server_keys';

  static String _urlPrefKey(ServerExtra extra) => switch (extra) {
        ServerExtra.store => storeUrlPrefKey,
        ServerExtra.sessions => hubUrlPrefKey,
        ServerExtra.browser => relayUrlPrefKey,
      };

  static String _baseUrl = '';
  static String _apiKey = '';
  static String _localApiKey = '';
  static bool _localServerOnWifi = false;
  static String _relayUrl = '';
  static String _relayApiKey = '';
  static String _hubUrl = '';
  static String _hubApiKey = '';
  static String _storeUrl = '';
  static String _storeApiKey = '';
  static String _deviceName = '';
  static int _cacheLimitMb = 1024;
  static final Map<ServerExtra, String> _foundUrls = {};
  static Map<String, String> _previousServerKeys = {};
  static Map<String, String> _storeNames = {};
  static Map<String, String> _storeIds = {};
  static Map<String, Set<String>> _storesApart = {};
  static Future<void>? _savingStoreNames;
  static String? _sessionId;

  /// The backend base URL, e.g. `https://cad-api.snail-shell.uk` - empty
  /// until [load] or [save] has run at least once.
  static String get baseUrl => _baseUrl;

  /// Sent as the `X-API-Key` header on every request - empty until [load]
  /// or [save] has run at least once.
  static String get apiKey => _apiKey;

  /// The API key most recently used to start the on-device standalone
  /// backend (see [saveLocalApiKey]/`server_management/termux_controller
  /// .dart`'s `startServer`/`restartServer`) - deliberately tracked
  /// separately from [apiKey] rather than reusing it directly, since
  /// [apiKey] reflects whichever server the client is *currently* pointed
  /// at (which may since have changed to a different, remote server) and
  /// would otherwise go stale as a record of what the local server was
  /// actually last told to use. Empty until a local start/restart has
  /// happened at least once, on this device, since install.
  static String get localApiKey => _localApiKey;

  /// Server Management's "Let VR headsets on this Wi-Fi connect": the on-device server listens on every network interface
  /// (`0.0.0.0`) instead of only inside the phone (`127.0.0.1`), so a headset on the same Wi-Fi can reach it at the phone's
  /// Wi-Fi address (see `vr_pairing/headset_pairing.dart`). Off by default; takes effect the next time the server starts.
  static bool get localServerOnWifi => _localServerOnWifi;

  /// The browser relay (`browser-relay/`, a `ws://` or `wss://` address) that Connect a VR headset puts in the pairing code, so the
  /// headset's Browser window works without typing. This app never connects to it; it only hands it on. Empty when not set.
  static String get relayUrl => _relayUrl;

  /// The relay's own key (`BROWSER_RELAY_API_KEY`) as saved; empty when it has none. What to send is [keyOf].
  static String get relayApiKey => _relayApiKey;

  /// The session hub (`session-hub/`, live sessions, `docs/live-sessions-scope.md`, LS-11; a `ws://` or `wss://` address) that Connect a
  /// VR headset puts in the pairing code (`h` / `hk`), so a headset can host a session without typing. This app never connects to it
  /// (the flat app does not join sessions yet, plan P6); it only hands it on. Empty when not set.
  static String get hubUrl => _hubUrl;

  /// The hub's own key (`SESSION_HUB_API_KEY`) as saved; empty when it has none. What to send is [keyOf].
  static String get hubApiKey => _hubApiKey;

  /// The project store (`project-store/`, shared storage, `docs/shared-storage-scope.md`): its address, and its own key
  /// (`PROJECT_STORE_API_KEY`) as saved. Found on the server or typed. Empty until set.
  static String get storeUrl => _storeUrl;
  static String get storeApiKey => _storeApiKey;

  /// The key to send to the store: see [keyOf]. **Use this, not [storeApiKey], for anything that calls the store.**
  static String get effectiveStoreApiKey => keyOf(ServerExtra.store);

  /// Whether the store can be called at all: it has an address and a key that may be sent there.
  static bool get storeConfigured => _storeUrl.isNotEmpty && effectiveStoreApiKey.isNotEmpty;

  /// **The store's name: the address this app first knew it by.** Everything kept on this device for a server project (unsent saves,
  /// local copies, sync state) is filed under it (`ServerProjectRoot.serverUrl`), so it never changes. [storeUrl] is where the store is
  /// reached now, and moving to another address changes only that (`docs/one-server-scope.md` section 5).
  static String get storeName => storeNameOf(_storeUrl);

  /// The name of the store reached at [address]: the address itself, unless it was given another ([nameStore]).
  static String storeNameOf(String address) {
    final url = withoutTrailingSlash(address);
    return _storeNames[url] ?? url;
  }

  /// **Which store a name belongs to:** the ID (`store_id` of its `/health`) of the store the work filed under [name] was made for. Learnt
  /// at the first answer, and from then on it changes only when the user says that one store took the place of another. Null: never learnt.
  static String? storeIdOf(String name) => _storeIds[name];

  /// The names that belong to the store with this ID. More than one when an app used two of its addresses before they could be compared.
  static List<String> storeNamesWithId(String id) => [
        for (final entry in _storeIds.entries)
          if (entry.value == id) entry.key,
      ];

  /// The addresses at which the store called [name] is reached, as far as the app knows.
  static List<String> storeAddressesOf(String name) => [
        for (final entry in _storeNames.entries)
          if (entry.value == name) entry.key,
        if (!_storeNames.containsKey(name) && !name.contains('#')) name,
      ];

  /// The names that are, or may be, the same store as [name], but were kept apart because unsent changes or an open project were in the way
  /// ([keepStoresApart]). Empty: nothing is left to do.
  static Set<String> storesKeptApartFrom(String name) => _storesApart[name] ?? const {};

  /// Whether any store is known.
  static bool get knowsStores => _storeIds.isNotEmpty;

  /// A name for the store with this ID at [address] when it is none of the stores the app has work for: the address if no store has that
  /// name yet, else the address with the ID.
  static String newStoreName(String address, String id, {Set<String> not = const {}}) {
    final url = withoutTrailingSlash(address);
    bool isFree(String name) =>
        !not.contains(name) && (_storeIds[name] ?? id) == id && !_storeNames.entries.any((entry) => entry.key != url && entry.value == name);
    var name = url;
    for (var i = 1; !isFree(name); i++) {
      name = i == 1 ? '$url#$id' : '$url#$id#$i';
    }
    return name;
  }

  /// The store at [address] answered with this ID. True: that is the store the address's name belongs to (from now on, when it was not
  /// learnt before). False: it is another one, or one the app also knows by another name. Then nothing is changed, and `StoreMover` has
  /// to find out ("Save and check").
  static Future<bool> rememberStoreId(String address, String id) async {
    final url = withoutTrailingSlash(address);
    if (url.isEmpty) return true;
    var isThatOne = true;
    await _changeStoreNames(() {
      final name = storeNameOf(url);
      if (_storeIds[name] case final known?) {
        isThatOne = known == id;
        return null;
      }
      isThatOne = storeNamesWithId(id).isEmpty;
      return isThatOne ? (at: {..._storeNames, url: name}, ids: {..._storeIds, name: id}, apart: _storesApart) : null;
    });
    return isThatOne;
  }

  /// From now on the store reached at [address] is the one called [name], which has this ID. One write; the saved address does not change.
  /// What was kept apart stays so, except the names in [settled].
  static Future<void> nameStore({required String address, required String name, required String id, Set<String> settled = const {}}) {
    final url = withoutTrailingSlash(address);
    return _changeStoreNames(() {
      final before = storeNameOf(url);
      final wasThisStore = (_storeIds[before] ?? id) == id;
      final apart = {...storesKeptApartFrom(name), if (wasThisStore) ...storesKeptApartFrom(before)}..removeAll({...settled, name, if (before != name) before});
      final marks = storesKeptApartFrom(name);
      if (before == name && _storeIds[name] == id && marks.length == apart.length) return null;
      return (at: {..._storeNames, url: name}, ids: {..._storeIds, name: id}, apart: {..._storesApart, name: apart});
    });
  }

  /// The store called [name] is, or may be, also the one called [other], but the two keep their names until what is in the way is sent.
  static Future<void> keepStoresApart(String name, String other) => _changeStoreNames(() => (
        at: _storeNames,
        ids: _storeIds,
        apart: {
          ..._storesApart,
          name: {...storesKeptApartFrom(name), other},
        },
      ));

  /// One change at a time, each made from what the one before it left: the home screen may learn an ID while an address is being saved.
  /// The disk first: names that are only in memory would be gone after a restart, with the address saved and the work under them hidden.
  static Future<void> _changeStoreNames(
    ({Map<String, String> at, Map<String, String> ids, Map<String, Set<String>> apart})? Function() change,
  ) async {
    while (_savingStoreNames != null) {
      await _savingStoreNames;
    }
    final next = change();
    if (next == null) return;
    final done = Completer<void>();
    _savingStoreNames = done.future;
    try {
      final prefs = await SharedPreferences.getInstance();
      final apart = {
        for (final entry in next.apart.entries)
          if (entry.value.isNotEmpty) entry.key: entry.value.toList(),
      };
      if (!await prefs.setString(storeNamesPrefKey, jsonEncode({'at': next.at, 'ids': next.ids, 'apart': apart}))) {
        throw StateError('the settings could not be written');
      }
      _storeNames = next.at;
      _storeIds = next.ids;
      _storesApart = next.apart;
    } finally {
      _savingStoreNames = null;
      done.complete();
    }
  }

  static void _readStoreNames(SharedPreferences prefs) {
    Object? decoded;
    try {
      decoded = jsonDecode(prefs.getString(storeNamesPrefKey) ?? '{}');
    } on FormatException {
      // Damaged: every store goes by its address.
    }
    Map<String, String> texts(Object? value) => {
          if (value is Map)
            for (final entry in value.entries)
              if ((entry.key, entry.value) case (final String key, final String text)) key: text,
        };
    _storeNames = texts(decoded is Map ? decoded['at'] : null);
    _storeIds = texts(decoded is Map ? decoded['ids'] : null);
    final apart = decoded is Map ? decoded['apart'] : null;
    _storesApart = {
      if (apart is Map)
        for (final entry in apart.entries)
          if ((entry.key, entry.value) case (final String name, final List<Object?> others)) name: others.whereType<String>().toSet(),
    };
  }

  /// The store the app uses is reached at [address], the server's own, from now on. [id] is the ID it gave there; the caller has
  /// checked that it is the same store (`StoreMover`). The key setting stays: what is sent is still [keyOf].
  ///
  /// The order matters if the app is stopped between two writes: the name first, so that the new address is never in use without it.
  static Future<void> moveStore({required String address, required String id}) async {
    final url = withoutTrailingSlash(address);
    await nameStore(address: url, name: storeName, id: id);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(foundUrlPrefKey(ServerExtra.store), url);
    _foundUrls[ServerExtra.store] = url;
    await prefs.setString(storeUrlPrefKey, url);
    _storeUrl = url;
  }

  /// The saved address of [extra], empty when none.
  static String urlOf(ServerExtra extra) => switch (extra) {
        ServerExtra.store => _storeUrl,
        ServerExtra.sessions => _hubUrl,
        ServerExtra.browser => _relayUrl,
      };

  /// The saved key of [extra] itself, empty when it has none.
  static String ownKeyOf(ServerExtra extra) => switch (extra) {
        ServerExtra.store => _storeApiKey,
        ServerExtra.sessions => _hubApiKey,
        ServerExtra.browser => _relayApiKey,
      };

  /// Origin ([originOf]) to key, for each server the app has left while a saved extra was still opened by that server's key: the
  /// extra goes on working, with its unsent changes, and each key still goes only to the address it was for.
  static Map<String, String> get previousServerKeys => Map.unmodifiable(_previousServerKeys);

  /// The key to send to [extra] at its saved address ([keyFor]).
  static String keyOf(ServerExtra extra) => keyFor(url: urlOf(extra), ownKey: ownKeyOf(extra));

  /// [keyForExtra] with the keys of previous servers: its own, else the key of the server it is at (this one, or one used before),
  /// else none. [serverUrl] / [serverKey] default to the connected server's.
  static String keyFor({required String url, required String ownKey, String? serverUrl, String? serverKey}) => keyForExtra(
        url: url,
        ownKey: ownKey,
        serverUrl: serverUrl ?? _baseUrl,
        serverKey: serverKey ?? _apiKey,
        previousKeys: _previousServerKeys,
      );

  /// Whether [url] (default: the saved one) is the address of [extra] that was found on the server.
  static bool isFound(ServerExtra extra, [String? url]) {
    final address = url ?? urlOf(extra);
    return address.isNotEmpty && address == _foundUrls[extra];
  }

  /// Whether something typed by hand is in use for [extra]: its address, or a key of its own. Decides whether "Advanced" starts open.
  static bool isTyped(ServerExtra extra) => (urlOf(extra).isNotEmpty && !isFound(extra)) || ownKeyOf(extra).isNotEmpty;

  /// The name this device gives the store (`X-Device-Name`): what other devices see as "who changed it". Settable; blank means the
  /// platform default ([defaultDeviceName]). Never used as identity.
  static String get deviceName => _deviceName;

  /// How much disk this device's copies of server project files may take (0 = no limit). Clean-up removes the least recently used copies
  /// first; a save waiting to be sent is kept elsewhere and is never touched by it.
  static int get cacheLimitMb => _cacheLimitMb;

  /// [deviceName], or the platform's own when none was set.
  static String get effectiveDeviceName => _deviceName.isNotEmpty ? _deviceName : defaultDeviceName();

  /// "Desktop" style default: the computer's name where it has a real one, otherwise the platform ("Android", "iOS").
  static String defaultDeviceName() {
    final host = Platform.localHostname.trim();
    if (host.isNotEmpty && host.toLowerCase() != 'localhost') return host;
    return switch (Platform.operatingSystem) {
      'android' => 'Android',
      'ios' => 'iOS',
      'macos' => 'Mac',
      'windows' => 'Windows PC',
      'linux' => 'Linux PC',
      final other => other,
    };
  }

  /// Whether both [baseUrl] and [apiKey] are non-empty - drives whether
  /// [ConnectionScreen] can pre-fill its fields and offer Connect on cold
  /// launch.
  static bool get isConfigured => _baseUrl.isNotEmpty && _apiKey.isNotEmpty;

  /// Sent as the `X-Document-Session` header on every `DocumentApiClient`/
  /// `SketchApiClient` request - identifies this app process's own
  /// document-editing session to the backend, so a second tab/device/app
  /// instance pointed at the same [baseUrl] (the backend has no isolation
  /// of its own beyond this header - see the backend's own
  /// `app.session_context` docstring) never shares or silently overwrites
  /// this session's in-memory Document/Sketch state. That cross-session
  /// clobbering - not this app's own Save-reuses-the-last-path behaviour -
  /// was the actual cause of a Save writing out a different, unrelated
  /// model.
  ///
  /// Generated once per process, lazily on first use, and cached for the
  /// rest of the process's lifetime - deliberately NOT reset by [load] or
  /// [save], so revisiting Connection Settings mid-session (which re-runs
  /// [load]) never orphans in-progress unsaved backend state under a freshly
  /// generated id.
  static String get sessionId => _sessionId ??= _generateSessionId();

  static String _generateSessionId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Populates the in-memory cache from `shared_preferences` - a no-op
  /// (leaves both empty) on first-ever launch, before any value has been
  /// [save]d.
  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _baseUrl = prefs.getString(serverUrlPrefKey) ?? '';
    _apiKey = prefs.getString(apiKeyPrefKey) ?? '';
    _localApiKey = prefs.getString(localApiKeyPrefKey) ?? '';
    _localServerOnWifi = prefs.getBool(localServerOnWifiPrefKey) ?? false;
    _relayUrl = prefs.getString(relayUrlPrefKey) ?? '';
    _relayApiKey = prefs.getString(relayApiKeyPrefKey) ?? '';
    _hubUrl = prefs.getString(hubUrlPrefKey) ?? '';
    _hubApiKey = prefs.getString(hubApiKeyPrefKey) ?? '';
    _storeUrl = prefs.getString(storeUrlPrefKey) ?? '';
    _storeApiKey = prefs.getString(storeApiKeyPrefKey) ?? '';
    _deviceName = prefs.getString(deviceNamePrefKey) ?? '';
    _cacheLimitMb = prefs.getInt(cacheLimitMbPrefKey) ?? 1024;
    _foundUrls.clear();
    for (final extra in ServerExtra.values) {
      final found = prefs.getString(foundUrlPrefKey(extra));
      if (found != null) _foundUrls[extra] = found;
    }
    _previousServerKeys = _readPreviousKeys(prefs);
    _readStoreNames(prefs);
  }

  static Map<String, String> _readPreviousKeys(SharedPreferences prefs) {
    try {
      final decoded = jsonDecode(prefs.getString(previousServerKeysPrefKey) ?? '{}');
      return {
        if (decoded is Map)
          for (final MapEntry(:key, :value) in decoded.entries)
            if (key is String && value is String) key: value,
      };
    } on FormatException {
      return {};
    }
  }

  /// Saves what the server's `/health` says about its extras, **only where nothing is saved** for one (what is saved wins). The extra's
  /// key, if one is saved, is left alone; with none, [keyOf] sends the server's key where that is allowed.
  static Future<void> adoptExtras(ServerExtrasHealth health) async {
    final prefs = await SharedPreferences.getInstance();
    for (final extra in ServerExtra.values) {
      if (urlOf(extra).isNotEmpty) continue;
      final address = health.addressOf(extra, _baseUrl);
      if (address == null || address.isEmpty) continue;
      // The note first: if the app stops between the two writes, an address is never taken for a typed one.
      await prefs.setString(foundUrlPrefKey(extra), address);
      _foundUrls[extra] = address;
      await prefs.setString(_urlPrefKey(extra), address);
      switch (extra) {
        case ServerExtra.store:
          _storeUrl = address;
        case ServerExtra.sessions:
          _hubUrl = address;
        case ServerExtra.browser:
          _relayUrl = address;
      }
    }
  }

  /// The server is about to change. If a saved extra is opened by the old server's key (no key of its own, at its address) and the new
  /// server is at another address, that key is kept for the old address ([previousServerKeys]); the new server's key is still never
  /// sent there. Arriving at an address forgets the key kept for it: the server's own key is used there.
  static Future<void> _keepPreviousKey(SharedPreferences prefs, {required String newBaseUrl}) async {
    final oldOrigin = originOf(_baseUrl);
    final newOrigin = originOf(newBaseUrl);
    final keys = _readPreviousKeys(prefs);
    final needed = ServerExtra.values.any((e) => ownKeyOf(e).isEmpty && urlOf(e).isNotEmpty && isAtServersOrigin(urlOf(e), _baseUrl));
    if (oldOrigin != null && oldOrigin != newOrigin && _apiKey.isNotEmpty && needed) keys[oldOrigin] = _apiKey;
    keys.remove(newOrigin);
    _previousServerKeys = keys;
    await prefs.setString(previousServerKeysPrefKey, jsonEncode(keys));
  }

  /// Saves (or, with empty strings, clears) the project store's address and key.
  static Future<void> saveStore({required String storeUrl, required String storeApiKey}) async {
    final prefs = await SharedPreferences.getInstance();
    final url = withoutTrailingSlash(storeUrl);
    final key = storeApiKey.trim();
    await prefs.setString(storeUrlPrefKey, url);
    await prefs.setString(storeApiKeyPrefKey, key);
    _storeUrl = url;
    _storeApiKey = key;
  }

  /// Saves the device name sent to the store (blank: use the platform default).
  static Future<void> saveDeviceName(String name) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(deviceNamePrefKey, name.trim());
    _deviceName = name.trim();
  }

  /// Saves the size limit of the local copies of server projects, in MB (0 = no limit).
  static Future<void> saveCacheLimitMb(int mb) async {
    final prefs = await SharedPreferences.getInstance();
    _cacheLimitMb = mb < 0 ? 0 : mb;
    await prefs.setInt(cacheLimitMbPrefKey, _cacheLimitMb);
  }

  /// Saves (or, with empty strings, clears) the session hub handed to a VR headset when pairing.
  static Future<void> saveHub({required String hubUrl, required String hubApiKey}) async {
    final prefs = await SharedPreferences.getInstance();
    final url = withoutTrailingSlash(hubUrl);
    final key = hubApiKey.trim();
    await prefs.setString(hubUrlPrefKey, url);
    await prefs.setString(hubApiKeyPrefKey, key);
    _hubUrl = url;
    _hubApiKey = key;
  }

  /// Saves (or, with empty strings, clears) the browser relay handed to a VR headset when pairing.
  static Future<void> saveRelay({required String relayUrl, required String relayApiKey}) async {
    final prefs = await SharedPreferences.getInstance();
    final url = relayUrl.trim();
    final key = relayApiKey.trim();
    await prefs.setString(relayUrlPrefKey, url);
    await prefs.setString(relayApiKeyPrefKey, key);
    _relayUrl = url;
    _relayApiKey = key;
  }

  /// Persists [baseUrl]/[apiKey] to `shared_preferences` and updates the
  /// in-memory cache every subsequent request reads from - called by
  /// [ConnectionScreen] only after its own health check against them
  /// succeeds, never speculatively.
  static Future<void> save({required String baseUrl, required String apiKey}) async {
    final prefs = await SharedPreferences.getInstance();
    await _keepPreviousKey(prefs, newBaseUrl: baseUrl);
    await prefs.setString(serverUrlPrefKey, baseUrl);
    await prefs.setString(apiKeyPrefKey, apiKey);
    _baseUrl = baseUrl;
    _apiKey = apiKey;
  }

  /// Stamps [key] as [localApiKey] - called by `TermuxController`'s own
  /// `startServer`/`restartServer` with whatever key it just exported as
  /// CAD_API_KEY inside Termux, so this always reflects what the local
  /// server actually has, independent of [save]'s own [apiKey] (which may
  /// point at a different server entirely by the time anything reads this
  /// back). Unlike [save], not gated on a health check succeeding first -
  /// the dispatched command may still fail for reasons this method can't
  /// see, so this records what was *attempted*, not a confirmed-working
  /// value; [ConnectionScreen]'s own health check on Connect is still what
  /// actually verifies it.
  static Future<void> saveLocalApiKey(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(localApiKeyPrefKey, key);
    _localApiKey = key;
  }

  static Future<void> saveLocalServerOnWifi(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(localServerOnWifiPrefKey, value);
    _localServerOnWifi = value;
  }

  /// Returns [localApiKey], generating and persisting a fresh random one
  /// first if it's still empty (first local start ever, on this device).
  /// This is what actually breaks a circular dependency that otherwise
  /// stops the local server from ever starting the *first* time: the
  /// backend refuses to start without a non-empty CAD_API_KEY (see
  /// app/auth.py), but [apiKey] only ever gets set by [save], which
  /// [ConnectionScreen] only calls after a *successful* health check
  /// against a server already running with that exact key - a server that,
  /// on first install, doesn't exist yet because nothing has started it.
  /// Using [apiKey] (or requiring the user type one in Connection Settings
  /// first) as the local server's own key would leave that loop with no
  /// way in. Generating [localApiKey] independently, right here, is what
  /// lets `TermuxController.startServer`/`pullAndStart`/`restartServer`
  /// bootstrap a working server with no pre-existing key at all - the
  /// Connection screen's own "Use Local Server" button then reads this
  /// same value back afterward.
  static Future<String> ensureLocalApiKey() async {
    if (_localApiKey.isNotEmpty) return _localApiKey;
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    final key = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    await saveLocalApiKey(key);
    return key;
  }

  /// The backend is a Raspberry Pi over a home internet connection and
  /// Cloudflare Tunnel, not localhost - allow real headroom for latency
  /// before treating a request as failed.
  static const Duration requestTimeout = Duration(seconds: 15);

  /// [DocumentApiClient]'s own default timeout, used for every `/document`
  /// call rather than [requestTimeout] - almost any of them (every Feature
  /// create/update, `GET /mesh`, native import/export, STEP/STL/glb export)
  /// can trigger a full-Part OCCT recompute server-side (`compute_part_
  /// bodies` replays the whole Feature history from scratch, uncached), and
  /// a complex helical/herringbone `GearFeature` - or worse, a `BevelGear`/
  /// `BevelPairFeature` (Tredgold-built flanks sewn into a solid, doubled
  /// for a pair's two members - the single most expensive build in
  /// this codebase) - alone can take well past [requestTimeout] on the Pi 5
  /// target hardware - see `docs/gear-design/` for the shape of that cost.
  /// [SketchApiClient]'s own calls (2D constraint solving via py-slvs) stay
  /// on the short [requestTimeout] - they've never been reported slow, and
  /// a genuinely unreachable server should still fail fast for those.
  /// Deliberately blanket across every `/document` endpoint rather than
  /// triaged call-by-call: which Parts are expensive is data-dependent (any
  /// call that touches a Part containing a slow Feature inherits its cost,
  /// not just the call that first created it), so a per-endpoint split
  /// would just be a slower-to-maintain, easier-to-get-wrong version of the
  /// same blanket allowance - raised from 90s to 180s (on-device feedback,
  /// bevel timeout investigation) for headroom on a complex Bevel Pair,
  /// alongside the `points_per_flank` control on both gear screens that
  /// lets a user dial the cost down directly.
  static const Duration documentRequestTimeout = Duration(seconds: 180);

  /// `docs/gear-design/13-spiral-bevel-pair.md`'s own real cost decision:
  /// a spiral `BevelPairFeature` create/update runs a real per-build
  /// meshing-phase search (`12-spiral-bevel-gear.md`'s own Spike C) on top
  /// of both members' own already-expensive build - that spike's own
  /// on-device numbers put a single search trial at 1-3s in the
  /// well-behaved regime but up to ~16s near/past a notch, times this
  /// app's own bounded ~33-trial eval budget (`app.document.bevel_pair`'s
  /// own `_PHASE_SEARCH_GRID_POINTS`/`_PHASE_SEARCH_REFINE_ITERATIONS`) -
  /// up to roughly 9 minutes for the search alone in the worst case, on
  /// top of both members' own build cost (which itself grows near a notch).
  /// [documentRequestTimeout]'s own 180s (already raised once for a plain,
  /// non-spiral Bevel Pair) is nowhere near enough headroom for this - a
  /// SECOND, dedicated raise, used only for a spiral Bevel Pair's own
  /// create/update call (`DocumentApiClient.createBevelPairFeature`/
  /// `updateBevelPairFeature`, gated on `spiralAngleDegrees != 0.0`) rather
  /// than raising every `/document` call's own timeout for a cost that's
  /// concentrated in exactly one Feature type's own worst case.
  static const Duration spiralBevelPairRequestTimeout = Duration(seconds: 720);
}
