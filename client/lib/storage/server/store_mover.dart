/// Moving to another address of the same store without losing anything (`docs/one-server-scope.md` section 5).
///
/// Nothing on this device is copied or renamed. The store keeps its **name** (`ApiConfig.storeName`: the address it was first known by,
/// which every project is filed under) and only the address the app connects to changes. A name belongs to one store, by its ID
/// (`ApiConfig.storeIdOf`): what is filed under it was made for that store and must reach no other. So before an address is given a name,
/// it must be right that the store there is that one. That is decided here. No widgets: the Storage screen asks and shows.
///
/// * **Proved:** both addresses answer now with the same `store_id` and the same `instance`.
/// * **Another store:** another `store_id`, or the same one with another `instance` (a copy of the store's folder).
/// * **Not known:** one does not answer. The `store_id` it had is then evidence, not proof, and the user is asked.
///
/// An address the app used before may have unsent changes filed under a name of its own, or a project open under it. Giving it another
/// name would hide those, so then the two are kept apart until they are sent and the app has been started again.
///
/// However unsent changes came to be under another name than the one in use, the Storage screen lists them ([StoreMover.leftBehind]), and the
/// user can have them sent to the storage in use ([StoreMover.checkTakeOver]). So no case above has to guess right for them to be found.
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
  const MoveAllowed({required this.address, required this.id, this.ownKey = '', this.question});

  final String address;
  final String id;

  /// The storage's own key at [address]; '' when the server's key opened it there.
  final String ownKey;
  final String? question;
}

/// The result of [StoreMover.checkTakeOver] when it may be done.
class TakeOverAllowed extends MoveAllowed {
  const TakeOverAllowed({required super.address, required super.id, super.question, required this.isProved, required this.projects, required this.missing});

  /// Whether it is proved to be the store the changes were made for.
  final bool isProved;

  /// The projects with unsent changes, and those of them the store does not have.
  final Set<String> projects;
  final Set<String> missing;
}

/// What is known about an address typed by hand.
class TypedAddress {
  const TypedAddress({required this.answer, this.name, this.note, this.question, this.nameIfNo});

  final StoreAnswer answer;

  /// The name to give the store there before the address is saved; null: leave it as it is, still to be found out.
  final String? name;

  /// What to tell the user once it is saved.
  final String? note;

  /// Not null: [name] and [note] are right only if the user answers yes. After a no it gets the name [nameIfNo].
  final String? question;
  final String? nameIfNo;
}

/// [copy]: the same ID, but not the same running store.
enum _Same { yes, copy, another, unknown }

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
    } catch (error) {
      return StoreAnswer(error: StoreError(0, 'unreachable', '$error')); // or an address that is not one
    }
  }

  // ------------------------------------------------------------------------------------------ the button

  /// What the Storage screen has to say about the storage in use.
  ///
  /// `unsettled`: the store there now is another one than its projects are filed for, or one the app also knows by another name, so unsent
  /// changes may be waiting. "Save and check" settles it.
  ///
  /// `offer`: the address "Use the server's address" would move to. Null when there is nothing to offer: no store is saved or no server is
  /// connected, the saved address is already the server's own, the server lists no store at its own address, or the saved store cannot say
  /// which one it is. That address is not asked yet: a key of the store's own goes there only once the user presses the button, and only if
  /// it is the same machine ([_ownKeyFor]).
  Future<({bool unsettled, String? offer})> look() async {
    final saved = ApiConfig.storeUrl;
    const nothing = (unsettled: false, offer: null);
    if (saved.isEmpty) return nothing;
    final here = await ask(saved, ApiConfig.effectiveStoreApiKey);
    if (here.identity case final identity?) {
      if (!await ApiConfig.rememberStoreId(saved, identity.id)) return (unsettled: true, offer: null);
    }
    final canCompare = here.answered ? here.identity != null : ApiConfig.storeIdOf(ApiConfig.storeNameOf(saved)) != null;
    if (!canCompare || !ApiConfig.isConfigured) return nothing;

    final server = ApiConfig.baseUrl;
    final client = _http ?? http.Client();
    try {
      final response = await client.get(Uri.parse('$server/health'), headers: {'X-API-Key': ApiConfig.apiKey}).timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) return nothing;
      final own = ServerExtrasHealth.parse(response.body).ownAddressOf(ServerExtra.store, server);
      return own == null || own.toLowerCase() == saved.toLowerCase() ? nothing : (unsettled: false, offer: own);
    } catch (_) {
      return nothing;
    } finally {
      if (_http == null) client.close();
    }
  }

  /// The storage's own key, for the server's own address: only when the storage is on that machine already. A key made for another machine is
  /// not sent to this one to find out (DIDSA VR: `store_settings.gd` `_own_key_for`).
  static String _ownKeyFor(String address) {
    String? host(String url) => Uri.tryParse(url)?.host.toLowerCase();
    return host(address) == host(ApiConfig.storeUrl) ? ApiConfig.storeApiKey : '';
  }

  /// Whether the app may go to [address] for the store it uses now. Changes nothing but what is known of the store in use: [move] does.
  Future<MoveCheck> checkMove(String address) async {
    final from = ApiConfig.storeUrl;
    final ownKey = _ownKeyFor(address);
    final toKey = ApiConfig.keyFor(url: address, ownKey: ownKey);
    final fromKey = ApiConfig.effectiveStoreApiKey;
    final (there, here) = await (ask(address, toKey), ask(from, fromKey)).wait;

    if (!there.answered) {
      if (there.error is StoreAuthError) {
        return MoveRefused(
          ownKey.isEmpty
              ? "Storage at $address refused the server's key, so nothing was changed."
                  '${ApiConfig.storeApiKey.isEmpty ? '' : ' The storage key saved here is for $from, another machine, so it was not sent. If it opens this '
                      'one too, type the address and that key under Advanced.'}'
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
    if (here.identity case final identity?) {
      if (!await ApiConfig.rememberStoreId(from, identity.id)) {
        return MoveRefused('Storage at $from may not be the one your projects here are kept for, so nothing was changed. Press "Save and check" first.');
      }
    }

    final same = await _compare(address, toKey, there, from, fromKey, here);
    final had = ApiConfig.storeIdOf(ApiConfig.storeName);
    if (same == _Same.copy) return MoveRefused('Storage at $address is a copy of the one at $from, not the same one, so nothing was changed.');
    if (same == _Same.unknown && had == null) {
      return MoveRefused('$from did not answer, and this app never learnt which store it was, so nothing was changed.');
    }
    if (same == _Same.another || had != target.id) {
      return MoveRefused('Storage at $address is another one, not the one at $from, so nothing was changed. '
          'To use that one instead, type its address under Advanced: what was not sent from here is kept.');
    }

    final hidden = await _hiddenBy(address, toKey, target, ApiConfig.storeName);
    if (hidden.why case final why?) return MoveRefused('Nothing was changed. $why Then come back to $from and try again.');
    return MoveAllowed(
      address: address,
      id: target.id,
      ownKey: ownKey,
      question: _join([if (same == _Same.unknown) _sameId(address, from), hidden.question]),
    );
  }

  /// Moves. Only for a [check] that was allowed, and whose question, if it had one, the user answered with yes.
  Future<void> move(MoveAllowed check) => ApiConfig.moveStore(address: check.address, id: check.id, ownKey: check.ownKey);

  // ------------------------------------------------------------------------------------------ an address typed by hand

  /// Whether [checkTyped] must run before [address] is saved: whenever the app has used a store before.
  static bool needsCheck(String address) => address.trim().isNotEmpty && (ApiConfig.storeUrl.isNotEmpty || ApiConfig.knowsStores);

  /// Finds out which store [address], about to be saved, reaches, and so which name it gets. [key] is what would be sent there.
  Future<TypedAddress> checkTyped(String address, String key) async {
    final url = withoutTrailingSlash(address);
    final current = url == ApiConfig.storeUrl ? '' : ApiConfig.storeUrl;
    final currentKey = current.isEmpty ? '' : ApiConfig.effectiveStoreApiKey;
    final currentName = current.isEmpty ? null : ApiConfig.storeName;
    final own = ApiConfig.storeNameOf(url);
    final (there, here) = await (ask(url, key), ask(current, currentKey)).wait;
    final identity = there.identity;
    if (identity == null) {
      return TypedAddress(
        answer: there,
        note: currentName == null || there.answered || currentName == own
            ? null
            : 'So it is not known whether it is the same storage as $current. What was not sent from there is kept for that address: save again here when this one answers, or go back.',
      );
    }
    final id = identity.id;
    final ownId = ApiConfig.storeIdOf(own);
    if (here.identity case final now?) await ApiConfig.rememberStoreId(current, now.id);

    // Names that are not this store's although their ID fits: a copy of it is running where they are.
    final not = <String>{};

    // The store in use now.
    if (currentName != null) {
      final itsId = ApiConfig.storeIdOf(currentName);
      switch (await _compare(url, key, there, current, currentKey, here)) {
        case _Same.yes when itsId == null || itsId == id:
          return _link(url, key, identity, there, name: currentName, seenAt: current, not: not);
        case _Same.copy:
          not.add(currentName);
        case _Same.unknown when !here.answered && currentName != own:
          if (itsId == id) return _link(url, key, identity, there, name: currentName, seenAt: current, not: not, ask: _sameId(url, current));
          if (itsId == null && await _holdsUnsent(currentName)) {
            return _link(url, key, identity, there, name: currentName, seenAt: current, not: not, ask: _neverLearnt(url, current));
          }
        case _:
      }
    }

    if (ownId == id && !not.contains(own)) return TypedAddress(answer: there, name: own);

    // Any other name the app has for the store with this ID.
    String? maybe;
    for (final name in ApiConfig.storeNamesWithId(id)) {
      if (name == own || not.contains(name)) continue;
      var isCopy = false;
      for (final other in ApiConfig.storeAddressesOf(name)) {
        if (other == url || other == current) continue;
        final otherKey = ApiConfig.keyFor(url: other, ownKey: '');
        final same = await _compare(url, key, there, other, otherKey, await ask(other, otherKey));
        if (same == _Same.yes) return _link(url, key, identity, there, name: name, seenAt: other, not: not);
        if (same == _Same.copy) isCopy = true;
      }
      isCopy ? not.add(name) : maybe ??= name;
    }
    if (maybe != null) {
      final seenAt = ApiConfig.storeAddressesOf(maybe).where((other) => other != url).firstOrNull ?? maybe.split('#').first;
      final question = seenAt != url ? _sameId(url, seenAt) : (await _holdsUnsent(maybe) ? _backAgain(url) : null);
      return _link(url, key, identity, there, name: maybe, seenAt: seenAt, not: not, ask: question);
    }

    // None the app knows. The address's own name is not for it when that belongs to another store: the versions, copies and changes filed
    // there would be taken for this one's.
    if (ownId == null && !not.contains(own)) return TypedAddress(answer: there, name: own);
    return TypedAddress(
      answer: there,
      name: ApiConfig.newStoreName(url, id, not: {...not, own}),
      note: 'Another storage answers at this address than the one this app knew there. What belongs to the other one is kept, and is not sent here.',
    );
  }

  /// Saves an address typed by hand, and what [checkTyped] found out about it ([typed]; null when it needed no check). The name first: if
  /// the app is stopped in between, the address is never in use under the wrong name. [yes] is the user's answer to its question.
  static Future<void> saveTyped(String address, String ownKey, TypedAddress? typed, {bool yes = true}) async {
    if ((typed?.answer.identity, yes ? typed?.name : typed?.nameIfNo) case (final identity?, final name?)) {
      await ApiConfig.nameStore(address: address, name: name, id: identity.id);
    }
    await ApiConfig.saveStore(storeUrl: address, storeApiKey: ownKey);
  }

  /// [url] reaches the store called [name], also seen at [seenAt] ([ask] null: proved now). From now on it has that name, unless that would
  /// hide something filed under the name it has. [not]: names it must not have.
  Future<TypedAddress> _link(
    String url,
    String key,
    StoreIdentity identity,
    StoreAnswer there, {
    required String name,
    required String seenAt,
    required Set<String> not,
    String? ask,
  }) async {
    final isSame = '${ask == null ? 'It is' : 'It may be'} the same storage as $seenAt';
    final own = ApiConfig.storeNameOf(url);
    if (own == name) return TypedAddress(answer: there, name: name, note: '$isSame.');
    final hidden = not.contains(own) ? const _Hidden() : await _hiddenBy(url, key, identity, name);
    if (hidden.why case final why?) {
      return TypedAddress(
        answer: there,
        note: '$isSame, but the two are kept apart for now. $why Then save here again. What was not sent from $seenAt is kept for that address.',
      );
    }
    final ownIsFree = !not.contains(own) && (ApiConfig.storeIdOf(own) ?? identity.id) == identity.id;
    return TypedAddress(
      answer: there,
      name: name,
      note: 'It is the same storage as $seenAt: your projects and unsent changes are as they were.',
      question: _join([ask, hidden.question]),
      nameIfNo: ownIsFree ? own : ApiConfig.newStoreName(url, identity.id, not: {...not, own, name}),
    );
  }

  // ------------------------------------------------------------------------------------------ unsent changes under another name

  /// The unsent changes on this device that are not for the storage in use: by the name they are filed under, with the projects. Read from
  /// the disk, so **whatever way they came to be there, they are never out of sight**. The empty name: made by an older version of the app,
  /// and it is not known for which storage.
  Future<Map<String, Set<String>>> leftBehind() async {
    final found = <String, Set<String>>{};
    try {
      final all = [for (final unsent in await _syncStore.unsent()) if (unsent.hasQueue) unsent];
      final inUse = ApiConfig.storeName;
      for (final unsent in all) {
        if (unsent.root case final root? when root.serverUrl != inUse) (found[root.serverUrl] ??= {}).add(root.project);
      }
      final unnamed = [for (final unsent in all) if (unsent.root == null) unsent];
      if (unnamed.isNotEmpty && ApiConfig.storeUrl.isEmpty) found[''] = {};
      if (unnamed.isEmpty || !ApiConfig.storeConfigured) return found;
      final listed = await _call(ApiConfig.storeUrl, ApiConfig.effectiveStoreApiKey, (client) => client.listProjects());
      for (final unsent in unnamed) {
        ServerProjectRoot? whose;
        for (final name in {inUse, ...ApiConfig.storeNames}) {
          for (final project in listed) {
            final root = ServerProjectRoot(serverUrl: name, project: project.name);
            if (whose == null && _syncStore.isOf(unsent, root)) whose = root;
          }
        }
        if (whose?.serverUrl != inUse) (found[whose?.serverUrl ?? ''] ??= {}).addAll([if (whose != null) whose.project]);
      }
    } catch (_) {
      // What could be read is told; the rest when the storage answers.
    }
    return found;
  }

  /// Whether the unsent changes filed under [name] ([leftBehind]) may be sent to the storage in use. Unless it is proved now that they are one
  /// store, there is a question, and only the user can answer it. Changes nothing: [takeOver] does.
  Future<MoveCheck> checkTakeOver(String name) async {
    final url = ApiConfig.storeUrl;
    final key = ApiConfig.effectiveStoreApiKey;
    final there = await ask(url, key);
    final identity = there.identity;
    if (identity == null) return MoveRefused('Storage at $url ${there.answered ? 'is too old to say which one it is' : 'did not answer'}, so nothing was changed.');
    if (!await ApiConfig.rememberStoreId(url, identity.id) && ApiConfig.storeIdOf(ApiConfig.storeName) != null) {
      return const MoveRefused('Nothing was changed. Press "Save and check" first: another storage answers here than before.');
    }
    final itsId = ApiConfig.storeIdOf(name);
    var isProved = false;
    final said = <String>[];
    for (final other in ApiConfig.storeAddressesOf(name)) {
      if (other == url) continue;
      final otherKey = ApiConfig.keyFor(url: other, ownKey: '');
      final answer = await ask(other, otherKey);
      final same = await _compare(url, key, there, other, otherKey, answer);
      if (same == _Same.copy || (same == _Same.another && answer.identity?.id == itsId)) {
        return MoveRefused('Those changes are for the storage at $other, which is another one and answers. Nothing was changed. Use that address to send them.');
      }
      if (same == _Same.yes && (itsId == null || itsId == identity.id)) isProved = true;
      if (same == _Same.another) said.add('$other answers just now, as another storage than this one.');
      if (same == _Same.unknown) {
        said.add(answer.error?.code != 'no_key'
            ? '$other gives no answer that tells just now.'
            : '$other was not asked, because this app has no key for it any more: it may still be running, and then going back to it is the way to send them.');
      }
    }
    if ({name, ApiConfig.storeName}.any(RemoteStorageService.namesInUse.contains)) {
      return const MoveRefused('Nothing was changed. A project was opened since the app was started. Start the app again, and do this before opening one.');
    }

    final Set<String> projects;
    final Set<String> missing;
    try {
      projects = (await leftBehind())[name] ?? const {};
      missing = projects.difference({for (final project in await _call(url, key, (client) => client.listProjects())) project.name});
    } on StoreError catch (error) {
      return MoveRefused('Storage at $url could not list its projects (${error.detail}), so nothing was changed.');
    }
    if (projects.isEmpty) return const MoveRefused('What this device holds could not be read just now, so nothing was changed. Try again.');
    said.add(itsId == null
        ? 'This app never learnt which storage that was.'
        : itsId == identity.id
            ? 'It had the same ID as this one, so it is this storage or a copy of it.'
            : 'It had another ID than this one, so it was another storage, or this one was set up anew.');
    return TakeOverAllowed(
      address: url,
      id: identity.id,
      isProved: isProved,
      projects: projects,
      missing: missing,
      question: _join([
        if (!isProved)
          'The changes were made for the storage first used at ${name.split('#').first}. ${said.join(' ')}\n\n'
              'Send them to $url? Say yes only if this is the same storage, or has taken its place. '
              'A file that is there already is not replaced: you are asked which one to keep.',
        if (missing.isNotEmpty) 'Not on this storage now: ${missing.join(', ')}. It will be made there again, with only the unsent files in it.',
      ]),
    );
  }

  /// Files the changes for the storage in use. Only for a [check] whose question, if any, the user answered with yes. No name changes, and
  /// nothing else filed under [name] does. Returns the projects of which something had to stay, and why; they are still listed.
  Future<Map<String, String>> takeOver(String name, TakeOverAllowed check) async {
    final stayed = <String, String>{};
    for (final project in check.projects) {
      try {
        if (check.missing.contains(project)) {
          await _call(check.address, ApiConfig.effectiveStoreApiKey, (client) => client.createProject(project));
        }
        final why = await _syncStore.handOver(
          ServerProjectRoot(serverUrl: name, project: project),
          ServerProjectRoot(serverUrl: ApiConfig.storeName, project: project),
          sameStore: check.isProved,
        );
        if (why != null) stayed[project] = why;
      } catch (error) {
        stayed[project] = error is StoreError ? error.detail : '$error'; // One that cannot be made there, or read here, must not hold up the others.
      }
    }
    return stayed;
  }

  // ------------------------------------------------------------------------------------------ shared

  Future<_Same> _compare(String a, String aKey, StoreAnswer first, String b, String bKey, StoreAnswer second) async {
    _Same? decide(StoreIdentity? one, StoreIdentity? two) {
      if (one == null || two == null) return _Same.unknown;
      if (one.id != two.id) return _Same.another;
      return one.instance == two.instance ? _Same.yes : null;
    }

    final once = decide(first.identity, second.identity);
    if (once != null) return once;
    // The same ID and another run: a copy, or the store was started again between the two answers. Ask both once more.
    final (again, againTwo) = await (ask(a, aKey), ask(b, bKey)).wait;
    return decide(again.identity, againTwo.identity) ?? _Same.copy;
  }

  /// Whether this device has unsent changes that are, or may be, filed under [name].
  Future<bool> _holdsUnsent(String name) async {
    try {
      return (await _syncStore.unsent()).any((unsent) => unsent.root == null || unsent.root!.serverUrl == name);
    } catch (_) {
      return true;
    }
  }

  /// What giving [address] the name [newName] would hide: a project in use, or unsent work, filed under the name it has now. When that name
  /// belongs to another store than [identity] nothing is in the way: it stays that store's, found again by its ID.
  Future<_Hidden> _hiddenBy(String address, String key, StoreIdentity identity, String newName) async {
    final name = ApiConfig.storeNameOf(address);
    if (name == newName || (ApiConfig.storeIdOf(name) ?? identity.id) != identity.id) return const _Hidden();
    if (RemoteStorageService.namesInUse.contains(name)) {
      return const _Hidden(why: 'A project was opened at this address since the app was started. Send its changes, close it, and start the app again.');
    }
    try {
      // A copy kept after Take theirs is not in the way: it is never sent, stays on the disk, and syncing first would drop it.
      final all = [for (final unsent in await _syncStore.unsent()) if (unsent.hasQueue) unsent];
      final named = {
        for (final unsent in all)
          if (unsent.root case final root? when root.serverUrl == name) root.project,
      };
      final unnamed = [for (final unsent in all) if (unsent.root == null) unsent];
      if (named.isEmpty && unnamed.isEmpty) return const _Hidden();
      final listed = {for (final project in await _call(address, key, (client) => client.listProjects())) project.name};
      bool isOf(UnsentProject unsent, String store) =>
          listed.any((project) => _syncStore.isOf(unsent, ServerProjectRoot(serverUrl: store, project: project)));
      // Only a project the store lists can be opened and sent.
      final waiting = {
        ...named.intersection(listed),
        for (final project in listed)
          if (unnamed.any((unsent) => _syncStore.isOf(unsent, ServerProjectRoot(serverUrl: name, project: project)))) project,
      };
      if (waiting.isNotEmpty) {
        return _Hidden(
          why: 'This app has unsent changes from when it used $address before (${waiting.join(', ')}). To send them, type that address under '
              'Advanced and save, open and sync each project, and start the app again.',
        );
      }
      final gone = named.difference(listed);
      if (gone.isEmpty && unnamed.every((unsent) => isOf(unsent, newName))) return const _Hidden();
      return _Hidden(
        question: 'This device also holds unsent changes of projects that are not on the server now'
            '${gone.isEmpty ? '' : ' (${gone.join(', ')})'}, perhaps renamed or deleted there. '
            '${gone.isEmpty ? 'If they were made while the app used $address, they' : 'They'} stay on this device, but cannot be sent. Go on?',
      );
    } catch (_) {
      return const _Hidden(why: 'This app could not check for unsent changes from when it used this address before. Make sure the storage answers.');
    }
  }

  static String? _join(List<String?> questions) {
    final asked = questions.nonNulls.join('\n\n');
    return asked.isEmpty ? null : asked;
  }

  static const String _onlyYes = 'Only say yes if you know: your unsent changes will be sent there.';

  static String _sameId(String address, String from) =>
      '$from cannot be asked just now. Storage at $address has the ID that $from had the last time it answered, so it is either the same '
      'storage or a copy of its folder.\n\nIs it the same one? $_onlyYes';

  static String _backAgain(String address) =>
      'Storage at $address has the ID of the storage this app has unsent changes for, which was first used here. So it is either that storage, '
      'back again, or an older copy of its folder.\n\nIs it the same one? $_onlyYes';

  static String _neverLearnt(String address, String from) =>
      '$from cannot be asked just now, and this app never learnt which storage it was. There may be unsent changes from there.\n\n'
      'Is storage at $address the same one? $_onlyYes';
}

/// What a change of name would hide ([StoreMover._hiddenBy]).
class _Hidden {
  const _Hidden({this.why, this.question});

  /// Why it must not be done now, and what to do first; null: nothing stands in the way.
  final String? why;

  /// It is for the user to say whether what cannot be sent may be left behind.
  final String? question;
}
