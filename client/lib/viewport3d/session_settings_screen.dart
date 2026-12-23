import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ai/ai_provider_settings_screen.dart';
import '../ai/ai_system_prompt_settings_screen.dart';
import '../config.dart';
import '../home/storage_screen.dart';
import '../mesh_viewer/mesh_viewer_settings_screen.dart';
import '../sketch/sketcher_settings_screen.dart';
import '../storage/project_root.dart';
import '../storage/server/remote_storage_service.dart';
import '../storage/storage_service.dart';
import 'controls_settings_screen.dart';

/// File > Settings… (bug report 2026-12-18, W4): the settings that used to need File > Exit and the home screen, reachable
/// while a project is open. It adds no settings of its own: each row pushes the screen that already exists.
///
/// **Cloud storage** reads the store's address and key live (`RemoteStorageService` takes its settings from `ApiConfig` on every
/// call), so a change needs no restart. While a server project is open the project is pinned to the store address it was opened
/// from, so changing the store could strand it: the row is refused while saves are still queued for it, and asks first otherwise.
class SessionSettingsScreen extends StatefulWidget {
  const SessionSettingsScreen({
    super.key,
    this.remote,
    this.projectRoot,
    this.storageService,
    this.httpClient,
    this.storageServiceFactory,
    this.onOpenScene,
    this.onConnectHeadset,
  });

  /// The project store service, and the open project; with a [ServerProjectRoot] the Cloud storage row is guarded.
  final RemoteStorageService? remote;
  final ProjectRoot? projectRoot;

  /// Handed to the Sketcher settings (its demo and file storage).
  final StorageService? storageService;

  /// Overridable for tests (passed to the Storage screen and the AI provider screen).
  final http.Client? httpClient;
  final StorageService Function()? storageServiceFactory;

  /// "Background, colour and scene…" and "Connect a headset…" live on the part screen: it passes what opens them.
  final Future<void> Function()? onOpenScene;
  final Future<void> Function()? onConnectHeadset;

  /// Null when cloud storage may be changed now, else why not.
  static String? cloudStorageRefusal(
      RemoteStorageService? remote, ProjectRoot? root) {
    if (remote == null || root is! ServerProjectRoot) return null;
    final status = remote.statusOf(root).value;
    // Another store answers there: nothing can be sent until that is settled, and the Storage screen is where. The saves stay on this
    // device under the name of their own store.
    if (status.otherStore != null) return null;
    final waiting = status.toSend;
    return waiting > 0
        ? 'Send or discard the waiting saves first ($waiting waiting).'
        : null;
  }

  @override
  State<SessionSettingsScreen> createState() => _SessionSettingsScreenState();
}

class _SessionSettingsScreenState extends State<SessionSettingsScreen> {
  /// Read once, so a rebuild does not flash 'Not set' for the backend address.
  final Future<SharedPreferences> _prefs = SharedPreferences.getInstance();

  Future<void> _push(
          BuildContext context, Widget Function(BuildContext) builder) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: builder));

  Future<void> _openCloudStorage(BuildContext context) async {
    final refusal = SessionSettingsScreen.cloudStorageRefusal(
        widget.remote, widget.projectRoot);
    if (refusal != null) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(content: Text(refusal)));
      return;
    }
    if (widget.projectRoot is ServerProjectRoot) {
      final go = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Change cloud storage?'),
          content: const Text(
            'A server project is open. It belongs to the store address it was opened from: if you change the address or key, '
            'this project cannot be reached until you change them back.',
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel')),
            TextButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Continue')),
          ],
        ),
      );
      if (go != true || !context.mounted) return;
    }
    final before = (
      url: ApiConfig.storeUrl,
      key: ApiConfig.storeApiKey,
      sent: ApiConfig.effectiveStoreApiKey,
      name: ApiConfig.storeName
    );
    await _push(
        context,
        (_) => StorageScreen(
            httpClient: widget.httpClient,
            storageServiceFactory: widget.storageServiceFactory));
    // The Storage screen saves on its own, so the guard is held here too: a save may have been queued while it was open. If the
    // store or key changed meanwhile, put them back. Another address of the same store (same name) strands nothing and stays, with the
    // key for it, which may be another one.
    final changed = ApiConfig.storeName != before.name ||
        (ApiConfig.storeUrl == before.url &&
            ApiConfig.effectiveStoreApiKey != before.sent);
    final lateRefusal = changed
        ? SessionSettingsScreen.cloudStorageRefusal(
            widget.remote, widget.projectRoot)
        : null;
    if (lateRefusal != null) {
      await ApiConfig.saveStore(storeUrl: before.url, storeApiKey: before.key);
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(SnackBar(
              content: Text(
                  '$lateRefusal The change to cloud storage was undone.')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget tile(String key, IconData icon, String title,
            Future<void> Function()? onTap,
            {String? subtitle}) =>
        ListTile(
          key: ValueKey(key),
          leading: Icon(icon),
          title: Text(title),
          subtitle: subtitle == null ? null : Text(subtitle),
          trailing: const Icon(Icons.chevron_right),
          enabled: onTap != null,
          onTap: onTap,
        );
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: SafeArea(
        child: ListView(
          key: const ValueKey('session-settings-list'),
          children: [
            tile('settings-cloud-storage', Icons.cloud_outlined,
                'Cloud storage', () => _openCloudStorage(context)),
            tile(
                'settings-ai-provider',
                Icons.auto_awesome_outlined,
                'AI provider',
                () => _push(
                    context,
                    (_) => AiProviderSettingsScreen(
                        httpClient: widget.httpClient))),
            tile(
                'settings-ai-prompt',
                Icons.chat_outlined,
                'AI system prompt',
                () => _push(
                    context, (_) => const AiSystemPromptSettingsScreen())),
            tile(
                'settings-sketcher',
                Icons.draw_outlined,
                'Sketcher',
                () => _push(
                    context,
                    (_) => SketcherSettingsScreen(
                        storageService: widget.storageService))),
            tile(
                'settings-mesh-viewer',
                Icons.view_in_ar_outlined,
                'Mesh viewer',
                () => _push(context, (_) => const MeshViewerSettingsScreen())),
            tile('settings-controls', Icons.mouse_outlined, 'Controls',
                () => _push(context, (_) => const ControlsSettingsScreen())),
            tile('settings-scene', Icons.palette_outlined,
                'Background, colour and scene', widget.onOpenScene),
            tile('settings-headset', Icons.vrpano_outlined, 'Connect a headset',
                widget.onConnectHeadset),
            const Divider(height: 1),
            FutureBuilder<SharedPreferences>(
              future: _prefs,
              builder: (context, snapshot) {
                final address =
                    snapshot.data?.getString(ApiConfig.serverUrlPrefKey) ?? '';
                return ListTile(
                  key: const ValueKey('settings-backend-server'),
                  leading: const Icon(Icons.dns_outlined),
                  title: const Text('Backend server'),
                  subtitle: Text(
                    address.isEmpty
                        ? 'Not set. To change it, Exit to the home screen.'
                        : 'Connected to $address. To change it, Exit to the home screen.',
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
