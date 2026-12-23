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
  const TypedAddress({required this.answer, this.name, this.settled = const {}, this.apartFrom, this.note, this.question, this.nameIfNo, this.noteIfNo});

  final StoreAnswer answer;

  /// The name to give the store there before the address is saved; null: leave it as it is, still to be found out.
  final String? name;

  /// Names it was kept apart from (`ApiConfig.storesKeptApartFrom`) and need not be any more, whatever the answer.
  final Set<String> settled;

  /// The name it should have, but cannot get before something is sent (`ApiConfig.keepStoresApart`).
  final String? apartFrom;

  /// What to tell the user once it is saved.
  final String? note;

  /// Not null: [name] and [note] are right only if the user answers yes. After a no, [nameIfNo] and [noteIfNo] are.
  final String? question;
  final String? nameIfNo;
  final String? noteIfNo;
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
  /// changes may be waiting; or the two names were kept apart until something was sent. "Save and check" settles it.
  ///
  /// `offer`: the address "Use the server's address" would move to. Null when there is nothing to offer: no store is saved or no server is
  /// connected, the saved address is already the server's own, the server lists no store at its own address, or the saved store cannot say
  /// which one it is. That address is not asked yet: a key of the store's own goes there only once the user presses the button.
  Future<({bool unsettled, String? offer})> look() async {
    final saved = ApiConfig.storeUrl;
    final isApart = ApiConfig.storesKeptApartFrom(ApiConfig.storeNameOf(saved)).isNotEmpty;
    final nothing = (unsettled: isApart, offer: null);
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
      return own == null || own.toLowerCase() == saved.toLowerCase() ? nothing : (unsettled: isApart, offer: own);
    } catch (_) {
      return nothing;
    } finally {
      if (_http == null) client.close();
    }
  }

  /// Whether the app may go to [address] for the store it uses now. Changes nothing but what is known of the store in use: [move] does.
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
      return MoveRefused('Storage at $address is another one, not the one at $from, so nothing was changed.');
    }

    final hidden = await _hiddenBy(address, toKey, target, ApiConfig.storeName);
    if (hidden.why case final why?) return MoveRefused('Nothing was changed. $why Then come back to $from and try again.');
    return MoveAllowed(
      address: address,
      id: target.id,
      question: _join([if (same == _Same.unknown) _sameId(address, from), hidden.question]),
    );
  }

  /// Moves. Only for a [check] that was allowed, and whose question, if it had one, the user answered with yes.
  Future<void> move(MoveAllowed check) => ApiConfig.moveStore(address: check.address, id: check.id);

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
        case _Same.yes when currentName != own && ApiConfig.storeNamesWithId(id).isEmpty && await _isNeeded(currentName):
          // The store in use was made anew since its name was given.
          return _link(url, key, identity, there, name: currentName, seenAt: current, not: not, ask: _replaced(current));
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

    // Any other name the app has for this store: by its ID, or because the two were kept apart before. An address that has this store's
    // name already is only asked about another one when something would be left behind there.
    final apart = {
      for (final name in ApiConfig.storesKeptApartFrom(own))
        if (await _isNeeded(name)) name,
    };
    final names = {
      ...apart,
      for (final name in ApiConfig.storeNamesWithId(id))
        if (ownId != id || (ApiConfig.storeAddressesOf(name).isNotEmpty && await _holdsUnsent(name, orMay: false))) name,
    }..removeAll({own, ...not});
    String? maybe;
    for (final name in names) {
      final itsId = ApiConfig.storeIdOf(name);
      final fits = itsId == null || itsId == id;
      var isCopy = false;
      var isElsewhere = false;
      for (final other in ApiConfig.storeAddressesOf(name)) {
        if (other == url) continue;
        final otherKey = other == current ? currentKey : ApiConfig.keyFor(url: other, ownKey: '');
        final answer = other == current ? here : await ask(other, otherKey);
        final same = await _compare(url, key, there, other, otherKey, answer);
        if (same == _Same.yes && fits) return _link(url, key, identity, there, name: name, seenAt: other, not: not);
        if (same == _Same.copy) isCopy = true;
        // The store it was made for, or for want of an ID the one that answers where it was made, is another one.
        if (same == _Same.another && itsId != id && (itsId ?? answer.identity?.id) == answer.identity?.id) isElsewhere = true;
      }
      if (isCopy) not.add(name);
      if (!isCopy && !isElsewhere) maybe ??= name;
    }
    if (maybe != null) {
      final itsId = ApiConfig.storeIdOf(maybe);
      final seenAt = ApiConfig.storeAddressesOf(maybe).where((other) => other != url).firstOrNull ?? maybe.split('#').first;
      final question = itsId == null ? _neverLearnt(url, seenAt) : (itsId == id ? _sameId(url, seenAt) : _replaced(seenAt));
      return _link(url, key, identity, there, name: maybe, seenAt: seenAt, not: not, ask: question);
    }

    // None the app knows by another name.
    if ((ownId ?? id) == id && !not.contains(own)) return TypedAddress(answer: there, name: own, settled: ApiConfig.storesKeptApartFrom(own));
    final separate = TypedAddress(answer: there, name: ApiConfig.newStoreName(url, id, not: {...not, own}), note: _otherStays);
    if (not.contains(own)) return separate;
    // Another store than the one this address was known for. Either that one is elsewhere now, or this one has taken its place.
    final others = ApiConfig.storeAddressesOf(own).where((other) => other != url).toList();
    for (final other in others) {
      final answer = other == current ? here : await ask(other, ApiConfig.keyFor(url: other, ownKey: ''));
      if (answer.identity?.id == ownId) return separate;
      // In use until now, and only not answering: what is unsent is for the store there.
      if (other == current && answer.identity == null) return separate;
    }
    if (await _isNeeded(own)) {
      return TypedAddress(answer: there, name: own, question: _replaced(url, others), nameIfNo: separate.name, noteIfNo: _otherStays);
    }
    return own == url && others.isEmpty ? TypedAddress(answer: there, name: own) : separate;
  }

  /// Saves an address typed by hand, and what [checkTyped] found out about it ([typed]; null when it needed no check). The name first: if
  /// the app is stopped in between, the address is never in use under the wrong name. [yes] is the user's answer to its question.
  static Future<void> saveTyped(String address, String ownKey, TypedAddress? typed, {bool yes = true}) async {
    if ((typed?.answer.identity, yes ? typed?.name : typed?.nameIfNo) case (final identity?, final name?)) {
      await ApiConfig.nameStore(address: address, name: name, id: identity.id, settled: typed!.settled);
    }
    if (typed?.apartFrom case final other?) await ApiConfig.keepStoresApart(ApiConfig.storeNameOf(address), other);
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
        apartFrom: name,
        note: '$isSame, but the two are kept apart for now. $why Then save here again. What was not sent from $seenAt is kept for that address.',
      );
    }
    final ownFits = (ApiConfig.storeIdOf(own) ?? identity.id) == identity.id;
    final ownIsFree = !not.contains(own) && ownFits;
    final leaves = !ownFits && await _isNeeded(own) ? ' What belongs to the storage that was at this address before is kept, and is not sent here.' : '';
    return TypedAddress(
      answer: there,
      name: name,
      settled: {name},
      note: 'It is the same storage as $seenAt: your projects and unsent changes are as they were.$leaves',
      question: _join([ask, hidden.question]),
      noteIfNo: 'What was not sent from $seenAt is kept, and is not sent here.',
      nameIfNo: ownIsFree ? own : ApiConfig.newStoreName(url, identity.id, not: {...not, own, name}),
    );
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

  /// Whether this device has unsent changes that are, or ([orMay]) may be, filed under [name].
  Future<bool> _holdsUnsent(String name, {bool orMay = true}) async {
    try {
      return (await _syncStore.unsent()).any((unsent) => unsent.root == null ? orMay : unsent.root!.serverUrl == name);
    } catch (_) {
      return true;
    }
  }

  /// Whether something would go to the wrong store if [name] were given to another one.
  Future<bool> _isNeeded(String name) async => RemoteStorageService.namesInUse.contains(name) || await _holdsUnsent(name);

  /// What giving [address] the name [newName] would hide: a project in use, or unsent work, filed under the name it has now. When that name
  /// belongs to another store than [identity] nothing is in the way: it stays that store's, found again by its ID.
  Future<_Hidden> _hiddenBy(String address, String key, StoreIdentity identity, String newName) async {
    final name = ApiConfig.storeNameOf(address);
    if (name == newName || (ApiConfig.storeIdOf(name) ?? identity.id) != identity.id) return const _Hidden();
    if (RemoteStorageService.namesInUse.contains(name)) {
      return const _Hidden(why: 'A project was opened at this address since the app was started. Send its changes, close it, and start the app again.');
    }
    try {
      final all = await _syncStore.unsent();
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
            '${gone.isEmpty ? 'If they were made while the app used $address, they' : 'They'} will not be found again after this. Go on?',
      );
    } catch (_) {
      return const _Hidden(why: 'This app could not check for unsent changes from when it used this address before. Make sure the storage answers.');
    }
  }

  static String? _join(List<String?> questions) {
    final asked = questions.nonNulls.join('\n\n');
    return asked.isEmpty ? null : asked;
  }

  static const String _otherStays =
      'Another storage answers at this address than the one this app knew there. What belongs to the other one is kept, and is not sent here.';

  static const String _onlyYes = 'Only say yes if you know: your unsent changes will be sent there.';

  static String _sameId(String address, String from) =>
      '$from cannot be asked just now. Storage at $address has the ID that $from had the last time it answered, so it is either the same '
      'storage or a copy of its folder.\n\nIs it the same one? $_onlyYes';

  static String _neverLearnt(String address, String from) =>
      '$from cannot be asked just now, and this app never learnt which storage it was. There may be unsent changes from there.\n\n'
      'Is storage at $address the same one? $_onlyYes';

  static String _replaced(String address, [List<String> others = const []]) =>
      'Storage at $address is not the one this app used there before, and there may be unsent changes, or an open project, from that one.'
      '${others.isEmpty ? '' : ' It was also used at ${others.join(', ')}, which does not answer as that storage now.'}\n\n'
      'Was it set up anew, to take the place of the old one? $_onlyYes';
}

/// What a change of name would hide ([StoreMover._hiddenBy]).
class _Hidden {
  const _Hidden({this.why, this.question});

  /// Why it must not be done now, and what to do first; null: nothing stands in the way.
  final String? why;

  /// It is for the user to say whether what cannot be sent may be left behind.
  final String? question;
}
