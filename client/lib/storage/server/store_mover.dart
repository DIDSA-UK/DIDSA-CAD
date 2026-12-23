/// Moving to another address of the same store without losing anything (`docs/one-server-scope.md` section 5).
///
/// Nothing on this device is copied or renamed. The store keeps its **name** (`ApiConfig.storeName`: the address it was first known by,
/// which every project is filed under) and only the address the app connects to changes. So the one thing that matters is to be right
/// that both addresses reach the same store, and that is decided here. No widgets: the Storage screen asks and shows.
///
/// * **Proved:** both answer now with the same `store_id` and the same `instance`.
/// * **Another store:** another `store_id`, or the same one with another `instance` (a copy of the store's folder).
/// * **Not known:** one does not answer. The `store_id` it had is then evidence, not proof, and the user is asked.
///
/// An address the app used before may have unsent changes filed under a name of its own, or a project open under it. Giving it another
/// name would hide those, so then the two are kept apart until they are sent and the app has been started again.
///
/// An address in use that could not be compared yet (no answer, no key) is **not settled**: it is compared at the next chance.
library;

import 'package:http/http.dart' as http;

import '../../config.dart';
import '../../server_extras.dart';
import '../project_root.dart';
import 'remote_storage_service.dart';
import 'store_client.dart';
import 'sync_state.dart';

/// What came back from asking one address for its `/health`.
class StoreAnswer {
  const StoreAnswer({this.health, this.error});

  final StoreHealth? health;

  /// Why there is no [health].
  final StoreError? error;

  bool get answered => health != null;
  bool get unreachable => error?.code == 'unreachable';
  StoreIdentity? get identity => health?.identity;
}

/// The result of [StoreMover.checkMove].
sealed class MoveCheck {
  const MoveCheck();
}

/// Not moved, and why.
class MoveRefused extends MoveCheck {
  const MoveRefused(this.message);

  final String message;
}

/// It is the same store, or ([question] not null) may be: then only the user can say.
class MoveAllowed extends MoveCheck {
  const MoveAllowed({required this.address, required this.id, this.question});

  final String address;
  final String id;
  final String? question;
}

/// What is known about an address typed by hand.
class TypedAddress {
  const TypedAddress({required this.answer, this.name, this.question, this.note});

  final StoreAnswer answer;

  /// The name to give the store there before the address is saved; null: leave it as it is.
  final String? name;

  /// Not null: [name] is right only if the user answers yes. After a no it is a store of its own.
  final String? question;

  /// What to tell the user once it is saved.
  final String? note;
}

enum _Same { yes, no, unknown }

class StoreMover {
  StoreMover({http.Client? httpClient, SyncStore? syncStore, this.timeout = const Duration(seconds: 8)})
      : _http = httpClient,
        _syncStore = syncStore ?? SyncStore();

  final http.Client? _http;
  final SyncStore _syncStore;
  final Duration timeout;

  Future<T> _call<T>(String url, String key, Future<T> Function(StoreClient client) action) async {
    final client = StoreClient(
      StoreSettings(url: url, apiKey: key, deviceName: ApiConfig.effectiveDeviceName),
      httpClient: _http,
      timeout: timeout,
    );
    try {
      return await action(client);
    } finally {
      client.close();
    }
  }

  /// Asks the store at [url] who it is. Never throws. With no key that may be sent there, it is not asked at all.
  Future<StoreAnswer> ask(String url, String key) async {
    if (key.isEmpty) return StoreAnswer(error: StoreError(0, 'no_key', 'There is no key for $url'));
    try {
      return StoreAnswer(health: await _call(url, key, (client) => client.health()));
    } on StoreError catch (error) {
      return StoreAnswer(error: error);
    } on StoreUnreachable catch (error) {
      return StoreAnswer(error: StoreError(0, 'unreachable', '$error'));
    } catch (error) {
      return StoreAnswer(error: StoreError(0, 'unreachable', '$error')); // an address that is not one
    }
  }

  // ------------------------------------------------------------------------------------------ the button

  /// The address "Use the server's address" would move to, or null when there is nothing to offer: no store is saved or no server is
  /// connected, the saved address is already the server's own, the server lists no store at its own address, or the saved store cannot
  /// say which one it is. The new address is not asked yet: a key of the store's own goes there only once the user presses the button.
  Future<String?> offer() async {
    final saved = ApiConfig.storeUrl;
    final server = ApiConfig.baseUrl;
    if (saved.isEmpty || !ApiConfig.isConfigured) return null;
    if (!ApiConfig.storeConfigured && ApiConfig.storeIdAt(saved) == null) return null; // it could never be compared
    final client = _http ?? http.Client();
    final String? own;
    try {
      final response = await client.get(Uri.parse('$server/health'), headers: {'X-API-Key': ApiConfig.apiKey}).timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) return null;
      own = ServerExtrasHealth.parse(response.body).ownAddressOf(ServerExtra.store, server);
    } catch (_) {
      return null;
    } finally {
      if (_http == null) client.close();
    }
    if (own == null || own.toLowerCase() == saved.toLowerCase()) return null;
    final here = await ask(saved, ApiConfig.effectiveStoreApiKey);
    if (here.identity case final identity?) await ApiConfig.rememberStoreId(saved, identity.id);
    final canCompare = here.answered ? here.identity != null : ApiConfig.storeIdAt(saved) != null;
    return canCompare ? own : null;
  }

  /// Whether the app may go to [address] for the store it uses now. Changes no setting that matters: [move] does.
  Future<MoveCheck> checkMove(String address) async {
    final from = ApiConfig.storeUrl;
    final toKey = ApiConfig.keyFor(url: address, ownKey: ApiConfig.storeApiKey);
    final fromKey = ApiConfig.effectiveStoreApiKey;
    final (there, here) = await (ask(address, toKey), ask(from, fromKey)).wait;

    if (!there.answered) {
      if (there.error is StoreAuthError) {
        return MoveRefused(
          ApiConfig.storeApiKey.isEmpty
              ? 'Storage at $address refused the key, so nothing was changed.'
              : "Storage at $address refused the storage key saved here, so nothing was changed. If your server now has one key for "
                  'everything, clear the key under Advanced, save, and try again.',
        );
      }
      return MoveRefused('Storage at $address did not answer, so nothing was changed. Try again when it does.');
    }
    final target = there.identity;
    if (target == null) return MoveRefused('Storage at $address is too old to say which one it is, so nothing was changed. Update the server first.');
    if (here.answered && here.identity == null) {
      return MoveRefused('Storage at $from is too old to say which one it is, so nothing was changed. Update the server first.');
    }

    if (here.identity case final identity?) await ApiConfig.rememberStoreId(from, identity.id);
    final same = await _compare(address, toKey, there, from, fromKey, here);
    if (same == _Same.no) return MoveRefused(_anotherStore(address, from, copy: here.identity?.id == target.id));
    if (same == _Same.unknown) {
      final had = ApiConfig.storeIdAt(from);
      if (had == null) return MoveRefused('$from did not answer, and this app never learnt which store it was, so nothing was changed.');
      if (had != target.id) return MoveRefused(_anotherStore(address, from, copy: false));
    }

    final hidden = await _hiddenBy(address, toKey, target, ApiConfig.storeName);
    if (hidden.blocks) {
      return MoveRefused('Nothing was changed. ${hidden.why} Then come back to $from and try again.');
    }
    final question = [if (same == _Same.unknown) _question(address, from), if (hidden.unknown) _unknownWork(address)].join('\n\n');
    return MoveAllowed(address: address, id: target.id, question: question.isEmpty ? null : question);
  }

  /// Moves. Only for a [check] that was allowed, and whose question, if it had one, the user answered with yes.
  Future<void> move(MoveAllowed check) => ApiConfig.moveStore(address: check.address, id: check.id);

  // ------------------------------------------------------------------------------------------ an address typed by hand

  /// Whether [address] could be another way to a store the app knows, so that [checkTyped] must run before it is saved: any address but
  /// the one in use, and that one too while it is not settled.
  static bool needsCheck(String address) {
    final url = withoutTrailingSlash(address);
    if (url.isEmpty) return false;
    if (url != ApiConfig.storeUrl) return ApiConfig.storeUrl.isNotEmpty || ApiConfig.knowsStoresBeside(url);
    final id = ApiConfig.storeIdAt(url);
    return id == null ? ApiConfig.knowsStoresBeside(url) : _namesake(id, ApiConfig.storeNameOf(url));
  }

  static bool _namesake(String id, String name) => ApiConfig.storesWithId(id).any((store) => store.name != name);

  /// Whether the store in use answers with the ID of one the app knows by another name and the two were never compared, so that unsent
  /// changes may be waiting under that name. "Save and check" settles it.
  Future<bool> isUnsettled() async {
    final saved = ApiConfig.storeUrl;
    if (ApiConfig.storeIdAt(saved) != null) return ApiConfig.isStoreOpen(saved);
    if (!ApiConfig.storeConfigured || !ApiConfig.knowsStoresBeside(saved)) return false;
    final identity = (await ask(saved, ApiConfig.effectiveStoreApiKey)).identity;
    return identity != null && !await ApiConfig.rememberStoreId(saved, identity.id);
  }

  /// Finds out whether [address], about to be saved, reaches a store the app already has a name for. [key] is what would be sent there.
  Future<TypedAddress> checkTyped(String address, String key) async {
    final url = withoutTrailingSlash(address);
    final current = url == ApiConfig.storeUrl ? '' : ApiConfig.storeUrl;
    final currentKey = current.isEmpty ? '' : ApiConfig.effectiveStoreApiKey;
    final (there, here) = await (ask(url, key), ask(current, currentKey)).wait;
    final identity = there.identity;
    if (identity == null) {
      return TypedAddress(
        answer: there,
        note: current.isEmpty || there.answered || ApiConfig.storeNameOf(url) == ApiConfig.storeName
            ? null
            : 'So it is not known whether it is the same storage as $current. What was not sent from there is kept for that address: save again here when this one answers, or go back.',
      );
    }
    if (here.identity case final now?) await ApiConfig.rememberStoreId(current, now.id);

    final name = ApiConfig.storeNameOf(url);

    // The store in use now: compared as it is, whatever is remembered.
    final withCurrent = await _compare(url, key, there, current, currentKey, here);
    if (withCurrent == _Same.yes) return _link(url, key, identity, there, name: ApiConfig.storeName, seenAt: current);
    // Both answered and are not the same store, but the app had them down as one: this address now reaches something else.
    if (withCurrent == _Same.no && name == ApiConfig.storeName) return _separate(url, identity, there);

    // The other names a store with this ID was used under. One proved to be another store is out, by whatever address.
    final not = {name, if (withCurrent == _Same.no) ApiConfig.storeName};
    final unsure = <String, String>{}; // name: address
    for (final store in ApiConfig.storesWithId(identity.id)) {
      if (not.contains(store.name)) continue;
      final other = store.address;
      final otherKey = other == null || other == current ? '' : ApiConfig.keyFor(url: other, ownKey: '');
      switch (await _compare(url, key, there, other ?? '', otherKey, await ask(other ?? '', otherKey))) {
        case _Same.yes:
          return _link(url, key, identity, there, name: store.name, seenAt: other!);
        case _Same.unknown:
          unsure.putIfAbsent(store.name, () => other ?? store.name);
        case _Same.no:
          not.add(store.name);
      }
    }
    unsure.removeWhere((name, _) => not.contains(name));
    // The one in use first: it is what the user is leaving.
    final asked = unsure.containsKey(ApiConfig.storeName) ? ApiConfig.storeName : unsure.keys.firstOrNull;
    if (asked != null) {
      return _link(url, key, identity, there, name: asked, seenAt: asked == ApiConfig.storeName && current.isNotEmpty ? current : unsure[asked]!, sure: false);
    }
    final knownId = ApiConfig.storeIdAt(url);
    if (knownId != null && knownId != identity.id) return _separate(url, identity, there);
    return TypedAddress(answer: there, name: name);
  }

  /// Saves an address typed by hand, and what [checkTyped] found out about it ([typed]; null when it needed no check). The name first: if
  /// the app is stopped in between, the address is never in use under the wrong name. [same] is the user's answer to its question.
  static Future<void> saveTyped(String address, String ownKey, TypedAddress? typed, {bool same = true}) async {
    if ((typed?.answer.identity, same || typed?.question == null ? typed?.name : ApiConfig.storeNameOf(address)) case (final identity?, final name?)) {
      await ApiConfig.nameStore(address: address, name: name, id: identity.id);
    }
    await ApiConfig.saveStore(storeUrl: address, storeApiKey: ownKey);
  }

  /// [url] reaches the store called [name], also seen at [seenAt] ([sure]: proved now). From now on it has that name, unless that would
  /// hide something filed under the name it has.
  Future<TypedAddress> _link(
    String url,
    String key,
    StoreIdentity identity,
    StoreAnswer there, {
    required String name,
    required String seenAt,
    bool sure = true,
  }) async {
    final isSame = '${sure ? 'It is' : 'It may be'} the same storage as $seenAt';
    if (ApiConfig.storeNameOf(url) == name) return TypedAddress(answer: there, note: '$isSame.');
    final hidden = await _hiddenBy(url, key, identity, name);
    if (hidden.blocks) {
      return TypedAddress(
        answer: there,
        note: '$isSame, but the two are kept apart for now. ${hidden.why} Then save here again. What was not sent from $seenAt is kept for that address.',
      );
    }
    final question = [if (!sure) _question(url, seenAt), if (hidden.unknown) _unknownWork(url)].join('\n\n');
    return TypedAddress(
      answer: there,
      name: name,
      question: question.isEmpty ? null : question,
      note: '$isSame: your projects and unsent changes are as they were.',
    );
  }

  TypedAddress _separate(String url, StoreIdentity identity, StoreAnswer there) {
    final name = ApiConfig.separateStoreName(url, identity.id);
    return TypedAddress(
      answer: there,
      name: name,
      note: name == ApiConfig.storeNameOf(url)
          ? null
          : 'Another storage answers at this address than the one this app knew there. What belongs to the other one is kept, and is not sent here.',
    );
  }

  // ------------------------------------------------------------------------------------------ shared

  Future<_Same> _compare(String a, String aKey, StoreAnswer first, String b, String bKey, StoreAnswer second) async {
    var (one, two) = (first.identity, second.identity);
    if (one == null || two == null) return _Same.unknown;
    if (one.isSameStoreAs(two)) return _Same.yes;
    if (one.id != two.id) return _Same.no;
    // The same ID and another run: a copy, or the store was started again between the two answers. Ask both once more.
    final (again, againTwo) = await (ask(a, aKey), ask(b, bKey)).wait;
    (one, two) = (again.identity, againTwo.identity);
    if (one == null || two == null) return _Same.unknown;
    return one.isSameStoreAs(two) ? _Same.yes : _Same.no;
  }

  /// What giving [address] the name [newName] would hide: a project in use, or unsent work, filed under the name it has now. Work of a
  /// store that used to be there (another ID than [identity]'s) stays findable by that ID (`ApiConfig.nameStore`) and must not be sent here.
  Future<_Hidden> _hiddenBy(String address, String key, StoreIdentity identity, String newName) async {
    final name = ApiConfig.storeNameOf(address);
    if (name == newName) return const _Hidden();
    final knownId = ApiConfig.storeIdAt(address);
    if (knownId != null && knownId != identity.id) return const _Hidden();
    if (RemoteStorageService.namesInUse.contains(name)) {
      return const _Hidden(why: 'A project was opened at this address since the app was started. Send its changes, close it, and start the app again.');
    }
    try {
      final all = await _syncStore.unsent();
      final waiting = {
        for (final unsent in all)
          if (unsent.root case final root? when root.serverUrl == name) root.project,
      };
      // A record from before records said whose they are can only be matched against projects the store lists.
      final unnamed = [for (final unsent in all) if (unsent.root == null) unsent];
      if (unnamed.isNotEmpty) {
        final projects = await _call(address, key, (client) => client.listProjects());
        for (final project in projects) {
          final here = ServerProjectRoot(serverUrl: name, project: project.name);
          final there = ServerProjectRoot(serverUrl: newName, project: project.name);
          if (unnamed.any((unsent) => _syncStore.isOf(unsent, here))) waiting.add(project.name);
          unnamed.removeWhere((unsent) => _syncStore.isOf(unsent, here) || _syncStore.isOf(unsent, there));
        }
      }
      if (waiting.isEmpty) return _Hidden(unknown: unnamed.isNotEmpty);
      return _Hidden(
        why: 'This app has unsent changes from when it used $address before (${waiting.join(', ')}). To send them, type that address under '
            'Advanced and save, open and sync each project, and start the app again.',
      );
    } catch (_) {
      return const _Hidden(why: 'This app could not check for unsent changes from when it used this address before. Make sure the storage answers.');
    }
  }

  static String _unknownWork(String address) =>
      'This device also holds unsent changes that it cannot match to a project on the server, perhaps of one that was renamed or deleted. '
      'If they were made while the app used $address, they will not be found again after this. Go on?';

  static String _anotherStore(String address, String from, {required bool copy}) => copy
      ? 'Storage at $address is a copy of the one at $from, not the same one, so nothing was changed.'
      : 'Storage at $address is another one, not the one at $from, so nothing was changed.';

  static String _question(String address, String from) =>
      '$from cannot be asked just now. Storage at $address has the ID that $from had the last time it answered, so it is either the same '
      'storage or a copy of its folder.\n\nIs it the same one? Only say yes if you know: your unsent changes will be sent there.';
}

/// What a change of name would hide ([StoreMover._hiddenBy]).
class _Hidden {
  const _Hidden({this.why, this.unknown = false});

  /// Why it must not be done now, and what to do first; null: nothing stands in the way.
  final String? why;

  /// There is unsent work that cannot be told apart, so the user is asked.
  final bool unknown;

  bool get blocks => why != null;
}
