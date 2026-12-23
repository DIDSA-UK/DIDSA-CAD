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
/// An address the app used before may have unsent changes filed under a name of its own. Giving it another name would hide them, so
/// then the two are kept apart until those are sent.
library;

import 'package:http/http.dart' as http;

import '../../config.dart';
import '../../server_extras.dart';
import '../project_root.dart';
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

  /// Not null: [name] is right only if the user says it is the same store.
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

    final waiting = await _unsentUnder(address, toKey, ApiConfig.storeName);
    if (waiting != null) {
      return MoveRefused(
        waiting.isEmpty
            ? 'This app could not check for unsent changes from when it used $address before, so nothing was changed. Try again.'
            : 'This app has unsent changes from when it used $address before (${waiting.join(', ')}), so nothing was changed. To send '
                'them, type that address under Advanced and save, then open and sync each project. After that, come back to $from and try again.',
      );
    }
    return MoveAllowed(address: address, id: target.id, question: same == _Same.yes ? null : _question(address, from));
  }

  /// Moves. Only for a [check] that was allowed, and whose question, if it had one, the user answered with yes.
  Future<void> move(MoveAllowed check) => ApiConfig.moveStore(address: check.address, id: check.id);

  // ------------------------------------------------------------------------------------------ an address typed by hand

  /// Whether typing [address] could be another way to a store the app knows, so that [checkTyped] must run before it is saved.
  static bool needsCheck(String address) {
    final url = withoutTrailingSlash(address);
    return url.isNotEmpty && url != ApiConfig.storeUrl && (ApiConfig.storeUrl.isNotEmpty || ApiConfig.knowsStores);
  }

  /// Finds out whether [address], about to replace the saved one, reaches a store the app already has a name for. [key] is what would be
  /// sent there. When it does not, or does not answer, nothing is said and it is saved as any address.
  Future<TypedAddress> checkTyped(String address, String key) async {
    final url = withoutTrailingSlash(address);
    final current = ApiConfig.storeUrl;
    final currentKey = ApiConfig.effectiveStoreApiKey;
    final (there, here) = await (ask(url, key), ask(current, currentKey)).wait;
    final identity = there.identity;
    if (identity == null) return TypedAddress(answer: there);
    if (here.identity case final now?) await ApiConfig.rememberStoreId(current, now.id);

    final name = ApiConfig.storeNameOf(url);
    final knownId = ApiConfig.storeIdAt(url);

    // The store in use now: compared as it is, whatever is remembered.
    var withCurrent = _Same.unknown;
    if (here.identity != null) {
      withCurrent = await _compare(url, key, there, current, currentKey, here);
      if (withCurrent == _Same.yes) return _link(url, key, there, to: current);
    }
    // Both answered and are not the same store, but the app had them down as one: the typed address now reaches something else.
    if (withCurrent == _Same.no && name == ApiConfig.storeName) return _separate(url, identity, there);
    if (knownId == identity.id) return TypedAddress(answer: there); // known here already: it keeps the name it has

    // A store seen before at an address that is not in use now, or that does not answer.
    final others = [
      for (final other in ApiConfig.storeAddressesWithId(identity.id))
        if (other != url && !(other == current && withCurrent == _Same.no)) other,
    ];
    final unsure = <String>[];
    for (final other in others) {
      if (other == current) {
        unsure.insert(0, other);
        continue;
      }
      final otherKey = ApiConfig.keyFor(url: other, ownKey: '');
      switch (await _compare(url, key, there, other, otherKey, await ask(other, otherKey))) {
        case _Same.yes:
          return _link(url, key, there, to: other);
        case _Same.unknown:
          unsure.add(other);
        case _Same.no:
      }
    }
    // Ask only when there is one store it can be: the one in use, or the only one left.
    final names = {for (final other in unsure) ApiConfig.storeNameOf(other)};
    if (unsure.isNotEmpty && (unsure.first == current || names.length == 1)) {
      return _link(url, key, there, to: unsure.first, question: _question(url, unsure.first));
    }
    if (knownId != null) return _separate(url, identity, there);
    return TypedAddress(answer: there);
  }

  /// Saves an address typed by hand, and what [checkTyped] found out about it ([typed]; null when it needed no check). The name first: if
  /// the app is stopped in between, the address is never in use under the wrong name. [same] is the user's answer to its question.
  static Future<void> saveTyped(String address, String ownKey, TypedAddress? typed, {bool same = true}) async {
    if (typed != null && (typed.question == null || same)) {
      if ((typed.name, typed.answer.identity) case (final name?, final identity?)) {
        await ApiConfig.nameStore(address: address, name: name, id: identity.id);
      }
    }
    await ApiConfig.saveStore(storeUrl: address, storeApiKey: ownKey);
  }

  /// [url] reaches the store used at [to]: from now on it has that store's name, unless changes not sent yet are filed under its own.
  Future<TypedAddress> _link(String url, String key, StoreAnswer there, {required String to, String? question}) async {
    final name = ApiConfig.storeNameOf(to);
    if (ApiConfig.storeNameOf(url) == name) return TypedAddress(answer: there, note: question == null ? 'It is the same storage as $to.' : null);
    final waiting = await _unsentUnder(url, key, name);
    if (waiting != null) {
      return TypedAddress(
        answer: there,
        note: '${question == null ? 'It is' : 'It may be'} the same storage as $to, but the two are kept apart for now: '
            '${waiting.isEmpty ? 'this app could not check for unsent changes from when it used this address before.' : 'this app has unsent changes from when it used this address before (${waiting.join(', ')}). Open and sync those projects.'} '
            'Unsent changes made at $to are sent when you go back to it.',
      );
    }
    return TypedAddress(answer: there, name: name, question: question, note: 'It is the same storage as $to: your projects and unsent changes are as they were.');
  }

  TypedAddress _separate(String url, StoreIdentity identity, StoreAnswer there) {
    final name = ApiConfig.separateStoreName(url, identity.id);
    if (name == ApiConfig.storeNameOf(url)) return TypedAddress(answer: there);
    return TypedAddress(
      answer: there,
      name: name,
      note: 'Another storage answers at this address than the one this app knew there. What belongs to the other one is kept, and is not sent here.',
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

  /// The projects with unsent work filed under the name [address] has now, if giving it the name [newName] would hide it. Null: none.
  /// Empty: it could not be found out. The names come from the store, because what is on the disk does not say them.
  Future<List<String>?> _unsentUnder(String address, String key, String newName) async {
    final name = ApiConfig.storeNameOf(address);
    if (name == newName) return null;
    try {
      final projects = await _call(address, key, (client) => client.listProjects());
      final waiting = [
        for (final project in projects)
          if (await _syncStore.hasUnsent(ServerProjectRoot(serverUrl: name, project: project.name))) project.name,
      ];
      return waiting.isEmpty ? null : waiting;
    } catch (_) {
      return const [];
    }
  }

  static String _anotherStore(String address, String from, {required bool copy}) => copy
      ? 'Storage at $address is a copy of the one at $from, not the same one, so nothing was changed.'
      : 'Storage at $address is another one, not the one at $from, so nothing was changed.';

  static String _question(String address, String from) =>
      '$from cannot be asked just now. Storage at $address has the ID that $from had the last time it answered, so it is either the same '
      'storage or a copy of its folder.\n\nOnly say yes if you know it is the same one: your unsent changes will be sent there.';
}
