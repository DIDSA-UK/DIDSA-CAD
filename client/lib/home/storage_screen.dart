import 'dart:async' show unawaited;

import 'package:flutter/services.dart' show TextInput;
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../config.dart';
import '../server_extras.dart';
import '../storage/server/store_client.dart';
import '../storage/server/store_mover.dart';
import '../storage/server/sync_state.dart';
import '../storage/storage_service.dart';
import '../storage/storage_service_factory.dart';
import 'home_theme.dart';

/// The home screen's Storage tile: where projects live. A **local folder** (the platform's own folder picker), and/or **cloud
/// storage** (the project store, `docs/shared-storage-scope.md`). Storage the server has switched on is found at Connect (the Server
/// screen) with nothing to type; another address, or a key of its own, goes under **Advanced**, which starts open when in use.
/// **Use the server's address** goes from an older address of the same storage to the server's own; what makes that safe is [StoreMover]'s.
class StorageScreen extends StatefulWidget {
  const StorageScreen({super.key, this.httpClient, this.storageServiceFactory, this.syncStore});

  /// Overridable for tests, so the check doesn't hit the real network.
  final http.Client? httpClient;

  /// Overridable for tests, so the local folder picker never touches a real platform picker.
  final StorageService Function()? storageServiceFactory;

  /// Overridable for tests: where unsent changes are kept.
  final SyncStore? syncStore;

  @override
  State<StorageScreen> createState() => _StorageScreenState();
}

class _StorageScreenState extends State<StorageScreen> {
  final _urlController = TextEditingController();
  final _keyController = TextEditingController();
  final _deviceController = TextEditingController();
  final _cacheController = TextEditingController();
  bool _obscureKey = true;
  bool _busy = false;
  String? _message;
  bool _messageIsError = false;
  String? _folderName;
  String? _folderError;

  late final StoreMover _mover = StoreMover(httpClient: widget.httpClient, syncStore: widget.syncStore);

  /// The server's own address for the storage in use at another one; null: nothing to offer.
  String? _offered;

  /// The storage in use may be one the app used before at another address: "Save and check" finds out.
  bool _unsettled = false;

  /// Unsent changes for another storage than the one in use ([StoreMover.leftBehind]).
  Map<String, Set<String>> _leftBehind = const {};

  /// Open when something typed is in use, or the saved address has no key that may be sent to it. Fixed when the screen opens.
  late final bool _openAdvanced = ApiConfig.isTyped(ServerExtra.store) || (ApiConfig.storeUrl.isNotEmpty && !ApiConfig.storeConfigured);

  /// What is in use when it needs no typing: nothing yet, or what was found on the server.
  String? get _statusText {
    if (ApiConfig.storeUrl.isEmpty) {
      return 'Not set up. Storage switched on in your server is found when you press Connect on the Server screen.';
    }
    if (!ApiConfig.isFound(ServerExtra.store)) return null;
    final here = isAtServersOrigin(ApiConfig.storeUrl, ApiConfig.baseUrl);
    return 'Found on ${here ? 'your server' : 'a server you used before'}: ${ApiConfig.storeUrl}';
  }

  StorageService get _storage => (widget.storageServiceFactory ?? createLocalStorageService)();

  @override
  void initState() {
    super.initState();
    _urlController.text = ApiConfig.storeUrl;
    _keyController.text = ApiConfig.storeApiKey;
    _deviceController.text = ApiConfig.deviceName;
    _cacheController.text = '${ApiConfig.cacheLimitMb}';
    _loadFolder();
    unawaited(_lookForOffer());
  }

  Future<void> _lookForOffer() async {
    final saved = ApiConfig.storeUrl;
    final ((:unsettled, offer: offered), left) = await (_mover.look(), _mover.leftBehind()).wait;
    if (!mounted || ApiConfig.storeUrl != saved) return;
    setState(() {
      _leftBehind = left;
      _offered = offered;
      _unsettled = unsettled;
    });
  }

  Future<void> _loadFolder() async {
    try {
      final root = await _storage.lastUsedProjectRoot();
      if (mounted) setState(() => _folderName = root?.displayName);
    } on StorageException {
      // No remembered folder, or its grant is gone: shown as "none chosen".
    }
  }

  Future<void> _chooseFolder() async {
    setState(() => _folderError = null);
    try {
      final root = await _storage.pickOrCreateProjectRoot();
      if (mounted) setState(() => _folderName = root.displayName);
    } on StorageException catch (e) {
      // Cancelling the picker is silent; anything else (no folder dialog available, a lost grant) is told.
      if (mounted && !e.message.contains('No folder was selected')) setState(() => _folderError = e.message);
    }
  }

  /// Runs [action], during which the screen cannot be left, and shows the message it returns. Whatever goes wrong, the screen is freed.
  Future<void> _whileBusy(Future<({String text, bool isError})?> Function() action) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    ({String text, bool isError})? message;
    try {
      message = await action();
    } catch (error) {
      message = (text: 'This could not be saved: $error', isError: true);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _message = message?.text;
      _messageIsError = message?.isError ?? false;
    });
    unawaited(_lookForOffer());
  }

  Future<void> _useServersAddress(String address) => _whileBusy(() async {
        final check = await _mover.checkMove(address);
        if (!mounted) return null;
        switch (check) {
          case MoveRefused(message: final why):
            return (text: why, isError: true);
          case MoveAllowed(question: final question):
            if (question != null && await _askFirst(question, canKeepApart: false) != true) return (text: 'Nothing was changed.', isError: false);
            await _mover.move(check);
            _urlController.text = ApiConfig.storeUrl;
            _keyController.text = ApiConfig.storeApiKey;
            return (
              text: 'Done. Storage is now used at $address. Your projects, their copies on this device and any unsent changes are as they were.',
              isError: false,
            );
        }
      });

  Future<void> _takeOver(String name) => _whileBusy(() async {
        final check = await _mover.checkTakeOver(name);
        if (!mounted) return null;
        switch (check) {
          case MoveRefused(message: final why):
            return (text: why, isError: true);
          case MoveAllowed(question: final question):
            if (question != null && await _askFirst(question, canKeepApart: false) != true) return (text: 'Nothing was changed.', isError: false);
            final stayed = await _mover.takeOver(name, check as TakeOverAllowed);
            if (stayed.isNotEmpty) {
              return (
                text: 'Not everything could be handed over. ${[for (final MapEntry(key: project, value: why) in stayed.entries) '$project: $why.'].join(' ')} '
                    'Whatever is still on this device is kept, and still listed on this screen. The rest is sent when you open its project.',
                isError: true,
              );
            }
            return (text: 'Done. Open each project to send its changes.', isError: false);
        }
      });

  /// True: the same storage, go on. False: keep it apart, as one of its own. Null: change nothing.
  Future<bool?> _askFirst(String question, {required bool canKeepApart}) => showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          key: const ValueKey('same-store-dialog'),
          title: const Text('Please check'),
          content: SingleChildScrollView(child: Text(question)),
          actions: [
            TextButton(key: const ValueKey('same-store-cancel'), onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
            if (canKeepApart)
              TextButton(key: const ValueKey('same-store-no'), onPressed: () => Navigator.of(context).pop(false), child: const Text('No, keep them apart')),
            TextButton(key: const ValueKey('same-store-yes'), onPressed: () => Navigator.of(context).pop(true), child: const Text('Yes')),
          ],
        ),
      );

  Future<void> _saveStore() => _whileBusy(() async {
        final url = _urlController.text.trim();
        final key = _keyController.text.trim();
        // Another address may be another way to a store the app knows. That is settled before it is saved, so that it is never in use
        // under the wrong name.
        TypedAddress? typed;
        var yes = true;
        if (StoreMover.needsCheck(url)) {
          typed = await _mover.checkTyped(url, ApiConfig.keyFor(url: url, ownKey: key));
          if (!mounted) return null;
          if (typed.question case final question?) {
            final said = await _askFirst(question, canKeepApart: true);
            if (said == null) return (text: 'Nothing was changed.', isError: false);
            yes = said;
          }
        }
        await StoreMover.saveTyped(url, key, typed, yes: yes);
        // Offers the address + key to the password manager.
        if (url.isNotEmpty && key.isNotEmpty) TextInput.finishAutofillContext();
        await ApiConfig.saveDeviceName(_deviceController.text);
        await ApiConfig.saveCacheLimitMb(int.tryParse(_cacheController.text.trim()) ?? ApiConfig.cacheLimitMb);
        if (url.isEmpty) {
          _keyController.clear();
          return (text: 'Cloud storage cleared.', isError: false);
        }

        final saved = ApiConfig.storeUrl;
        final sent = ApiConfig.effectiveStoreApiKey;
        final note = yes && typed?.note != null ? ' ${typed!.note}' : '';
        if (sent.isEmpty) {
          return (text: "Saved. This address is not your server's, so the server's key is not sent there: type the storage key too.$note", isError: true);
        }
        final answer = typed?.answer ?? await _mover.ask(saved, sent);
        if (answer.identity case final identity?) await ApiConfig.rememberStoreId(saved, identity.id);
        return switch (answer.error) {
          null => (text: 'Saved. Cloud storage answered.$note', isError: false),
          StoreAuthError() => (text: 'Saved, but cloud storage refused the key. If it has a key of its own, type it under Advanced.$note', isError: true),
          _ when answer.unreachable => (text: 'Saved, but cloud storage could not be reached at $url.$note', isError: true),
          final error => (text: 'Saved, but cloud storage answered: ${error.detail}$note', isError: true),
        };
      });

  @override
  Widget build(BuildContext context) => PopScope(canPop: !_busy, child: _screen(context));

  Widget _screen(BuildContext context) {
    final theme = Theme.of(context);
    final home = HomeTheme.of(HomePreferences.style.value);
    Widget heading(String text) => Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 10),
          child: Text(text.toUpperCase(), style: home.caption(color: home.accent, size: 11).copyWith(letterSpacing: 1.2)),
        );
    return Scaffold(
      appBar: AppBar(title: const Text('Storage')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
              children: [
                heading('Local folder'),
                Text(
                  _folderName == null ? 'No folder chosen yet. One is asked for the first time you save.' : _folderName!,
                  key: const ValueKey('local-folder-name'),
                  style: home.caption(size: 12, color: _folderName == null ? home.muted : home.foreground),
                ),
                if (_folderError != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(_folderError!, style: TextStyle(color: theme.colorScheme.error))),
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    key: const ValueKey('choose-local-folder'),
                    onPressed: _chooseFolder,
                    icon: const Icon(Icons.folder_outlined, size: 18),
                    label: const Text('Choose folder…'),
                  ),
                ),
                const SizedBox(height: 28),
                Divider(color: home.line),
                heading('Cloud storage'),
                Text('Projects kept on your own server, shared between your devices, with a local copy for offline work.', style: home.caption(size: 12)),
                const SizedBox(height: 16),
                if (_statusText case final status?)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(status, key: const ValueKey('store-status'), style: home.caption(size: 12, color: home.foreground)),
                  ),
                if (_unsettled)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      'This may not be the storage your projects here are kept for, or it may be one this app used before at another address. Press "Save and '
                      'check" to find out where unsent changes belong.',
                      key: const ValueKey('store-unsettled'),
                      style: home.caption(size: 12, color: home.accent),
                    ),
                  ),
                for (final MapEntry(key: name, value: projects) in _leftBehind.entries) ...[
                  Text(
                    name.isEmpty
                        ? 'This device also holds unsent changes from an older version of the app, which did not note the storage they are for. '
                            'If you used another address before, type it under Advanced and save.'
                        : 'This device also holds unsent changes for storage first used at ${name.split('#').first}: ${projects.join(', ')}. '
                            '${ApiConfig.storeUrl.isEmpty ? 'They are kept until that address is used again.' : 'They are kept, and are not sent to the storage in use now.'}',
                    key: ValueKey('store-left-behind-$name'),
                    style: home.caption(size: 12, color: home.accent),
                  ),
                  if (name.isNotEmpty && ApiConfig.storeUrl.isNotEmpty)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        key: ValueKey('store-take-over-$name'),
                        onPressed: _busy ? null : () => _takeOver(name),
                        child: const Text('Send them to this storage…'),
                      ),
                    ),
                  const SizedBox(height: 8),
                ],
                if (_offered case final offered?) ...[
                  Text(
                    'Your server also has storage at its own address, $offered. If it is the same storage, which is checked first, one address is '
                    'enough for everything. Projects, copies on this device and unsent changes stay as they are.',
                    key: const ValueKey('store-offer'),
                    style: home.caption(size: 12),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton(
                      key: const ValueKey('use-servers-address'),
                      onPressed: _busy ? null : () => _useServersAddress(offered),
                      child: const Text("Use the server's address"),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                ExpansionTile(
                  key: const ValueKey('store-advanced'),
                  tilePadding: EdgeInsets.zero,
                  title: const Text('Advanced'),
                  subtitle: const Text('Another address, or a key of its own'),
                  initiallyExpanded: _openAdvanced,
                  maintainState: true,
                  childrenPadding: const EdgeInsets.only(top: 8),
                  children: [
                    // A password manager fills these as a username (the address) + password (the key) pair.
                    AutofillGroup(
                      child: Column(
                        children: [
                          TextField(
                            key: const ValueKey('store-url-field'),
                            controller: _urlController,
                            keyboardType: TextInputType.url,
                            autofillHints: const [AutofillHints.username, AutofillHints.url],
                            decoration: const InputDecoration(labelText: 'Address', hintText: 'https://storage.example.com'),
                          ),
                          const SizedBox(height: 12),
                          TextField(
                            key: const ValueKey('store-key-field'),
                            controller: _keyController,
                            obscureText: _obscureKey,
                            autofillHints: const [AutofillHints.password],
                            decoration: InputDecoration(
                              labelText: 'Key',
                              suffixIcon: IconButton(
                                icon: Icon(_obscureKey ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                                onPressed: () => setState(() => _obscureKey = !_obscureKey),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      "Leave the key empty to use the server's key. That works only for storage at the server's own address.",
                      style: home.caption(size: 11),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('device-name-field'),
                  controller: _deviceController,
                  decoration: InputDecoration(labelText: "This device's name", hintText: ApiConfig.defaultDeviceName()),
                ),
                const SizedBox(height: 4),
                Text('Other devices see this name next to a change. It is a label, not a login.', style: home.caption(size: 11)),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('cache-limit-field'),
                  controller: _cacheController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'Room for local copies (MB, 0 = no limit)'),
                ),
                const SizedBox(height: 4),
                Text(
                  'The least recently used copies of server files are removed when this is exceeded; they download again when opened. A save waiting to be sent is never removed.',
                  style: home.caption(size: 11),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerRight,
                  child: OutlinedButton(
                    key: const ValueKey('store-save-button'),
                    onPressed: _busy ? null : _saveStore,
                    child: _busy ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Text('Save and check'),
                  ),
                ),
                if (_message != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(_message!, key: const ValueKey('store-message'), style: TextStyle(color: _messageIsError ? theme.colorScheme.error : home.muted)),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
