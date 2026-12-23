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

  /// For each extra: the address that was found on the server rather than typed (kept beside the saved address; the two differ once
  /// something else is typed), and whether its saved key is one carried over from a server the app has since left (see [save]).
  static String foundUrlPrefKey(ServerExtra extra) => '${_urlPrefKey(extra)}_found';
  static String carriedKeyPrefKey(ServerExtra extra) => '${_keyPrefKey(extra)}_carried';

  static String _urlPrefKey(ServerExtra extra) => switch (extra) {
        ServerExtra.store => storeUrlPrefKey,
        ServerExtra.sessions => hubUrlPrefKey,
        ServerExtra.browser => relayUrlPrefKey,
      };

  static String _keyPrefKey(ServerExtra extra) => switch (extra) {
        ServerExtra.store => storeApiKeyPrefKey,
        ServerExtra.sessions => hubApiKeyPrefKey,
        ServerExtra.browser => relayApiKeyPrefKey,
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
  static final Set<ServerExtra> _carriedKeys = {};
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

  /// The key to send to [extra] ([keyForExtra]): its own, else the server's when it is at the server's own address, else none.
  static String keyOf(ServerExtra extra) =>
      keyForExtra(url: urlOf(extra), ownKey: ownKeyOf(extra), serverUrl: _baseUrl, serverKey: _apiKey);

  /// Whether [url] (default: the saved one) is the address of [extra] that was found on the server.
  static bool isFound(ServerExtra extra, [String? url]) {
    final address = url ?? urlOf(extra);
    return address.isNotEmpty && address == _foundUrls[extra];
  }

  /// Whether something typed by hand is in use for [extra]: its address, or a key of its own. Decides whether "Advanced" starts open.
  static bool isTyped(ServerExtra extra) =>
      (urlOf(extra).isNotEmpty && !isFound(extra)) || (ownKeyOf(extra).isNotEmpty && !_carriedKeys.contains(extra));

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
    _carriedKeys.clear();
    for (final extra in ServerExtra.values) {
      final found = prefs.getString(foundUrlPrefKey(extra));
      if (found != null) _foundUrls[extra] = found;
      if (prefs.getBool(carriedKeyPrefKey(extra)) ?? false) _carriedKeys.add(extra);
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

  static Future<void> _setOwnKey(SharedPreferences prefs, ServerExtra extra, String key, {required bool carried}) async {
    await prefs.setString(_keyPrefKey(extra), key);
    await prefs.setBool(carriedKeyPrefKey(extra), carried);
    carried ? _carriedKeys.add(extra) : _carriedKeys.remove(extra);
    switch (extra) {
      case ServerExtra.store:
        _storeApiKey = key;
      case ServerExtra.sessions:
        _hubApiKey = key;
      case ServerExtra.browser:
        _relayApiKey = key;
    }
  }

  /// The server is about to change. An extra that was opened by the server's key (no key of its own, at the server's address) keeps
  /// that key as its own when the app moves to another address, so it goes on working, with its unsent changes; the new server's key is
  /// still never sent to it. Coming back to that address, the carried key is dropped and it follows the server's key again.
  static Future<void> _carryExtraKeys(SharedPreferences prefs, {required String newBaseUrl}) async {
    final oldBaseUrl = _baseUrl;
    final oldKey = _apiKey;
    final oldOrigin = originOf(oldBaseUrl);
    final newOrigin = originOf(newBaseUrl);
    for (final extra in ServerExtra.values) {
      final url = urlOf(extra);
      if (url.isEmpty) continue;
      if (_carriedKeys.contains(extra) && originOf(url) == newOrigin) {
        await _setOwnKey(prefs, extra, '', carried: false);
      } else if (oldOrigin != newOrigin && ownKeyOf(extra).isEmpty && oldKey.isNotEmpty && isAtServersOrigin(url, oldBaseUrl)) {
        await _setOwnKey(prefs, extra, oldKey, carried: true);
      }
    }
  }

  /// What [saveStore] and friends write as the key. A carried key was never typed: it stays with the address it was for, and is dropped
  /// when the address is changed to another one.
  static Future<String> _keyToSave(SharedPreferences prefs, ServerExtra extra, {required String url, required String key}) async {
    if (!_carriedKeys.contains(extra)) return key;
    if (key == ownKeyOf(extra) && originOf(url) == originOf(urlOf(extra))) return key;
    await prefs.setBool(carriedKeyPrefKey(extra), false);
    _carriedKeys.remove(extra);
    return key == ownKeyOf(extra) ? '' : key;
  }

  /// Saves (or, with empty strings, clears) the project store's address and key.
  static Future<void> saveStore({required String storeUrl, required String storeApiKey}) async {
    final prefs = await SharedPreferences.getInstance();
    final url = withoutTrailingSlash(storeUrl);
    final key = await _keyToSave(prefs, ServerExtra.store, url: url, key: storeApiKey.trim());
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
    final key = await _keyToSave(prefs, ServerExtra.sessions, url: url, key: hubApiKey.trim());
    await prefs.setString(hubUrlPrefKey, url);
    await prefs.setString(hubApiKeyPrefKey, key);
    _hubUrl = url;
    _hubApiKey = key;
  }

  /// Saves (or, with empty strings, clears) the browser relay handed to a VR headset when pairing.
  static Future<void> saveRelay({required String relayUrl, required String relayApiKey}) async {
    final prefs = await SharedPreferences.getInstance();
    final url = relayUrl.trim();
    final key = await _keyToSave(prefs, ServerExtra.browser, url: url, key: relayApiKey.trim());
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
    await _carryExtraKeys(prefs, newBaseUrl: baseUrl);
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
