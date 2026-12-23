/// What this app is made of, and whose work the slicing is.
library;

import 'dart:async' show unawaited;

import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../config.dart';
import '../layout/desktop_width.dart';
import 'offline/engine_notices.dart';
import 'offline/offline_profiles.dart' show kOfflineSlicer;
import 'slicer_api.dart';

const String kOrcaSourceUrl = 'https://github.com/OrcaSlicer/OrcaSlicer';
const String kDidsaSourceUrl = 'https://github.com/DIDSA-UK/DIDSA-CAD';

class AboutCreditsScreen extends StatefulWidget {
  const AboutCreditsScreen({super.key, this.info, this.httpClient, this.openLink});

  /// What the server said about its slicer, when that is known already. Otherwise it is asked, and the page does without if it is not there.
  final SlicerInfo? info;

  /// Overridable for tests.
  final http.Client? httpClient;
  final Future<void> Function(Uri link)? openLink;

  @override
  State<AboutCreditsScreen> createState() => _AboutCreditsScreenState();
}

class _AboutCreditsScreenState extends State<AboutCreditsScreen> {
  late SlicerInfo? _info = widget.info;

  @override
  void initState() {
    super.initState();
    if (_info == null && ApiConfig.isConfigured) unawaited(_ask());
  }

  Future<void> _ask() async {
    final api = SlicerApi(httpClient: widget.httpClient);
    try {
      final info = await api.info();
      if (mounted) setState(() => _info = info);
    } on SlicerApiException {
      // The credits stand without it.
    } finally {
      if (widget.httpClient == null) api.close();
    }
  }

  Future<void> _open(String link) async {
    final uri = Uri.parse(link);
    if (widget.openLink case final open?) return open(uri);
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final version = info?.version;
    final link = info != null && info.sourceUrl.startsWith('https://') ? info.sourceUrl : kOrcaSourceUrl;
    Widget heading(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
          child: Text(text, style: Theme.of(context).textTheme.titleMedium),
        );
    return Scaffold(
      appBar: AppBar(title: const Text('About and credits')),
      body: SafeArea(
        child: DesktopMaxWidth(
          child: ListView(
            children: [
              heading('Slicing'),
              ListTile(
                key: const ValueKey('credit-orca'),
                leading: const Icon(Icons.layers_outlined),
                title: Text(version == null ? 'OrcaSlicer' : 'OrcaSlicer $version'),
                subtitle: Text(
                  'Turns parts into print files, on the server. It is a separate program by the OrcaSlicer project and its contributors, and builds '
                  'on Bambu Studio, PrusaSlicer and Slic3r. Licence: ${info == null || info.licence.isEmpty ? 'AGPL-3.0' : info.licence}.\n$link',
                ),
                isThreeLine: true,
                trailing: const Icon(Icons.open_in_new),
                onTap: () => _open(link),
              ),
              ListTile(
                key: const ValueKey('credit-kiri'),
                leading: const Icon(Icons.layers_outlined),
                title: Text('${kOfflineSlicer.engine} ${kOfflineSlicer.version}'),
                subtitle: Text(
                  'Turns parts into print files inside the app, without a server. By Stewart Allen (GridSpace) and contributors, with the libraries Clipper, JSPoly, '
                  'three.js and earcut. Only its code for filament printers is here, slightly changed. Licence: ${kOfflineSlicer.licence}.\n${kOfflineSlicer.sourceUrl}',
                ),
                isThreeLine: true,
                trailing: const Icon(Icons.open_in_new),
                onTap: () => _open(kOfflineSlicer.sourceUrl),
              ),
              heading('DIDSA Design Tools'),
              ListTile(
                key: const ValueKey('credit-didsa'),
                leading: const Icon(Icons.view_in_ar_outlined),
                title: const Text('This app and its server'),
                subtitle: const Text(
                  'Copyright 2026 DIDSA-UK and contributors. The app: Apache License 2.0. The server: GNU Affero General Public License 3.0 '
                  '(AGPL-3.0).\n$kDidsaSourceUrl',
                ),
                isThreeLine: true,
                trailing: const Icon(Icons.open_in_new),
                onTap: () => _open(kDidsaSourceUrl),
              ),
              heading('Everything else'),
              ListTile(
                key: const ValueKey('credit-packages'),
                leading: const Icon(Icons.description_outlined),
                title: const Text('Licences of the other software in this app'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  registerEngineNotices();
                  showLicensePage(context: context, applicationName: 'DIDSA Design Tools', applicationLegalese: 'Copyright 2026 DIDSA-UK and contributors');
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
