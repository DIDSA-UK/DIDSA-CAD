/// Asking an AI for better settings, or for the numbers of a printer or filament of the user's own, and taking in its answer.
///
/// Nothing goes anywhere before the user has seen all of it and agreed, and nothing that comes back is used before they have seen every number
/// (`ai_review_screen.dart`). The answer goes the same way whether it came at once, as a file or by paste.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show Clipboard;
import 'package:material_ui/material_ui.dart';

import '../ai/ai_provider.dart';
import '../ai/ai_provider_preferences.dart';
import '../ai/ai_provider_settings_screen.dart';
import '../config.dart';
import '../home/home_theme.dart' show pushHomeRoute;
import 'ai_about_print.dart';
import 'ai_answer.dart';
import 'ai_request.dart';
import 'ai_review_screen.dart';
import 'my_filament_form.dart' show filamentNumbers;
import 'my_printer_form.dart' show plateOf, printerNumbers;
import 'my_profiles.dart';
import 'slicer_api.dart';
import 'slicer_controller.dart';
import 'slicer_files.dart';
import 'slicer_format.dart';
import 'slicer_pickers.dart';
import 'slicer_widgets.dart';

/// Overridable for tests: the AI, and the ways in and out of the app.
class AiDoors {
  const AiDoors({this.provider, this.pickText, this.pasteText, this.giveFile});

  final AiProvider? provider;
  final Future<String?> Function()? pickText;
  final Future<String?> Function()? pasteText;
  final Future<SaveOutcome> Function(File file, String name)? giveFile;
}

/// The [MyProfile] that was kept, or true when new settings are in use. Null when nothing came of it.
Future<Object?> askAi(BuildContext context, SlicerController slicer, AiJob job, {AiDoors doors = const AiDoors()}) =>
    pushHomeRoute<Object>(context, (_) => AiAskScreen(slicer: slicer, job: job, doors: doors));

/// The keys and addresses this device knows: none of them may be in what is sent.
Iterable<String> _secrets() sync* {
  for (final address in [ApiConfig.baseUrl, ApiConfig.relayUrl, ApiConfig.hubUrl, ApiConfig.storeUrl, AiProviderPreferences.localBaseUrl]) {
    yield address;
    yield Uri.tryParse(address)?.host ?? '';
  }
  yield* [
    ApiConfig.apiKey, ApiConfig.localApiKey, ApiConfig.relayApiKey, ApiConfig.hubApiKey, ApiConfig.storeApiKey, //
    AiProviderPreferences.localApiKey ?? '', AiProviderPreferences.openAiApiKey, AiProviderPreferences.anthropicApiKey,
  ];
}

class AiAskScreen extends StatefulWidget {
  const AiAskScreen({super.key, required this.slicer, required this.job, this.doors = const AiDoors()});

  final SlicerController slicer;
  final AiJob job;
  final AiDoors doors;

  @override
  State<AiAskScreen> createState() => _AiAskScreenState();
}

class _AiAskScreenState extends State<AiAskScreen> {
  SlicerController get _slicer => widget.slicer;
  AiJob get _job => widget.job;

  final TextEditingController _wanted = TextEditingController(), _wish = TextEditingController();

  /// The printer or filament of the server's that a new one is based on.
  late String? _base = switch (_job) {
    AiJob.tune => null,
    AiJob.printer => _slicer.printer?.own?.base ?? _slicer.printer?.id,
    AiJob.filament => _slicer.filament?.own?.base ?? _slicer.filament?.id,
  };

  bool _ready = false;

  /// What of the design may go along. A model can be sensitive, so it is asked for anew each time.
  bool _withPictures = true, _withModels = false;

  /// What is going on, in words, or null.
  String? _busy;
  String? _problem;

  /// Goes up when an answer that is still on its way is no longer wanted.
  int _turn = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadProvider());
  }

  Future<void> _loadProvider() async {
    await AiProviderPreferences.load();
    if (mounted) setState(() => _ready = true);
  }

  @override
  void dispose() {
    _wanted.dispose();
    _wish.dispose();
    super.dispose();
  }

  bool get _hasProvider => widget.doors.provider != null || AiProviderPreferences.isActiveProviderConfigured;

  /// Who gets it, as the user knows them.
  String get _providerName => widget.doors.provider != null
      ? 'the AI'
      : switch (AiProviderPreferences.activeProvider) {
          'openai' => 'OpenAI',
          'anthropic' => 'Anthropic',
          _ => Uri.tryParse(AiProviderPreferences.localBaseUrl)?.host ?? 'the AI',
        };

  Iterable<Filament> get _theirs => _slicer.filaments.where((f) => f.own == null);

  String? get _baseName => switch (_job) {
        AiJob.printer => _slicer.printers.where((p) => p.id == _base).firstOrNull?.name,
        _ => _theirs.where((f) => f.id == _base).firstOrNull?.name,
      };

  /// Why nothing can be asked yet, or null.
  String? get _missing {
    if (_job == AiJob.tune) return _slicer.hasParts && _slicer.parts.isNotEmpty ? null : 'Put a part on the plate first: the settings depend on it.';
    if (_wanted.text.trim().isEmpty) return _job == AiJob.printer ? 'Type which printer it is.' : 'Type which filament it is.';
    if (checkProfileName(_wanted.text) case final wrong?) return wrong;
    return _baseName == null ? 'Choose what it is based on.' : null;
  }

  // ---------------------------------------------------------------------------------------------- out

  Future<PrinterDetails> _basePrinter() => _slicer.api.printer(_base!);

  Future<(Filament, Map<String, double>)> _baseFilament() async {
    final base = _theirs.firstWhere((f) => f.id == _base);
    return (base, filamentNumbers(base, await _slicer.api.defaults(printer: _slicer.printer!.sent, filament: base.id, quality: _slicer.quality!.id)));
  }

  /// The request, or null when it cannot be made or must not go: [_problem] then says why.
  Future<AiRequest?> _request({required bool pictures, required bool models}) async {
    final wanted = _wanted.text.trim(), wish = _wish.text.trim();
    // It would lie over the buttons of the next screen.
    ScaffoldMessenger.of(context).clearSnackBars();
    setState(() {
      _busy = 'Putting it together…';
      _problem = null;
    });
    String? problem;
    try {
      final request = switch (_job) {
        AiJob.tune => await aboutPrint(_slicer, wish: wish, pictures: pictures, models: models),
        AiJob.printer => aboutNewPrinter(await _basePrinter(), wanted: wanted, wish: wish),
        AiJob.filament => switch (await _baseFilament()) { (final base, final usual) => aboutFilament(_slicer, base, usual, wanted: wanted, wish: wish) },
      };
      for (final typed in [wish, wanted, request.printer, request.filament]) {
        if (whatMustNotGo(typed, secrets: _secrets()) case final why?) problem ??= '$why Take it out before you send this to an AI: “${plainText(typed, most: 80)}”';
      }
      if (problem == null) return request;
    } on SlicerApiException catch (e) {
      problem = e.message;
    } catch (e) {
      problem = "This couldn't be put together: ${plainText('$e')}";
    } finally {
      if (mounted) {
        setState(() {
          _busy = null;
          _problem = problem;
        });
      }
    }
    return null;
  }

  Future<void> _send() async {
    final provider = widget.doors.provider ?? AiProviderPreferences.active, to = _providerName;
    final request = await _request(pictures: _withPictures && provider.capabilities.supportsVision, models: false);
    if (request == null || !mounted) return;
    final message = request.message;
    final agreed = await pushHomeRoute<bool>(
      context,
      (_) => AiPreviewScreen(title: 'What $to gets', texts: [('The message', message)], pictures: request.pictures, others: const [], yes: 'Send to $to', icon: Icons.send_outlined),
    );
    if (agreed != true || !mounted) return;
    final turn = ++_turn;
    setState(() => _busy = 'Waiting for an answer. This can take a few minutes.');
    String? problem;
    String answer = '';
    try {
      answer = (await provider.sendScopingTurn([
        AiChatMessage(role: AiMessageRole.user, text: message, images: [for (final png in request.pictures) AiImageAttachment(bytes: png, mimeType: 'image/png')]),
      ]))
          .assistantText;
    } catch (e) {
      problem = 'No answer came. ${plainText('$e')}';
    }
    if (!mounted || turn != _turn) return;
    setState(() {
      _busy = null;
      _problem = problem;
    });
    if (problem == null) await _take(answer);
  }

  /// It has gone out already: only the answer is not waited for.
  void _stopWaiting() => setState(() {
        _turn++;
        _busy = null;
      });

  Future<void> _share() async {
    final request = await _request(pictures: _withPictures, models: _withModels);
    if (request == null || !mounted) return;
    final files = request.files;
    final texts = [for (final file in files) if (file.name.endsWith('.md') || file.name.endsWith('.json')) (file.name, utf8.decode(file.bytes))];
    final share = canSharePrintFiles && widget.doors.giveFile == null;
    final agreed = await pushHomeRoute<bool>(
      context,
      (_) => AiPreviewScreen(
        title: 'What is in the zip',
        texts: texts,
        pictures: request.pictures,
        others: [for (final file in files) if (file.name.endsWith('.stl')) '${file.name}, the part itself (${formatBytes(file.bytes.length)})'],
        note: _job != AiJob.tune || request.models.isNotEmpty
            ? null
            : _withModels
                ? 'The 3D model is too large to go along, so it is not in the zip.'
                : 'The 3D model is not in the zip.',
        yes: share ? 'Share the zip' : 'Save the zip',
        icon: share ? Icons.share_outlined : Icons.save_outlined,
      ),
    );
    if (agreed != true || !mounted) return;
    const name = 'didsa-slicer-for-ai.zip';
    try {
      final outcome = await giveFile(
        await _slicer.temporaryFolder(),
        name,
        (file) => file.writeAsBytes(request.toZip()),
        widget.doors.giveFile ?? (share ? sharePrintFile : (file, name) => savePrintFile(file, name, title: 'Save the zip')),
      );
      if (outcome == SaveOutcome.saved) _say('Saved as $name. Give it to an AI, and bring its answer back here.');
    } catch (e) {
      if (mounted) setState(() => _problem = "Couldn't make the file: ${plainText('$e')}");
    }
  }

  // ---------------------------------------------------------------------------------------------- in

  Future<void> _fromFile() async {
    final String? text;
    try {
      text = await (widget.doors.pickText ?? () => pickSmallText(most: kMostAnswerLetters, tooLarge: 'This file is far too large to be an answer.'))();
    } on FormatException catch (e) {
      return _refuse(e.message);
    } on FileSystemException catch (e) {
      return _refuse("This device couldn't read the file: ${e.osError?.message ?? e.message}.");
    }
    if (text != null) await _take(text);
  }

  Future<void> _paste() async {
    final text = await (widget.doors.pasteText ?? () async => (await Clipboard.getData(Clipboard.kTextPlain))?.text)();
    if (text == null || text.trim().isEmpty) return _refuse('Nothing has been copied. Copy all of the AI\'s reply, then come back and tap Paste.');
    await _take(text);
  }

  /// Checks an answer and shows it. It is only ever put before the user.
  Future<void> _take(String text) async {
    if (!mounted) return;
    setState(() {
      _problem = null;
      _busy = 'Checking the answer…';
    });
    final Widget Function(BuildContext) next;
    try {
      final answer = readAiAnswer(text);
      next = switch (_job) {
        AiJob.tune => _tuned(answer),
        AiJob.filament => _filament(answer, await _baseFilament()),
        AiJob.printer => _printer(answer, await _basePrinter()),
      };
    } on FormatException catch (e) {
      return _refuse(e.message);
    } on SlicerApiException catch (e) {
      return _refuse(e.message);
    }
    if (!mounted) return;
    setState(() => _busy = null);
    final kept = await pushHomeRoute<Object>(context, next);
    if (kept != null && mounted) Navigator.of(context).pop(kept);
  }

  Widget Function(BuildContext) _tuned(AiAnswer answer) {
    checkAnswer(answer, job: _job, printer: _slicer.printer!.name, filament: _slicer.filament!.name, refuse: _slicer.checkSettings);
    final real = _slicer.meaningful({for (final change in answer.changes) change.name: change.to});
    final changes = [for (final change in answer.changes) if (real.containsKey(change.name)) change];
    if (changes.isEmpty) throw const FormatException('The AI would change nothing: every setting it names is as it says already.');
    return (_) => AiTuneScreen(slicer: _slicer, changes: changes);
  }

  Widget Function(BuildContext) _filament(AiAnswer answer, (Filament, Map<String, double>) from) {
    final (base, usual) = from;
    final printer = _slicer.printer!;
    checkAnswer(answer, job: _job, printer: printer.name, filament: base.name, refuse: (changes) => {
          for (final MapEntry(key: name, value: to) in changes.entries)
            name: !kMyFilamentRanges.containsKey(name)
                ? 'A filament has no such number.'
                : to is! num
                    ? 'It takes a number.'
                    : checkProfileNumber(kMyFilamentRanges, name, to.toDouble()) ?? (to > hottestFor(printer, name) ? 'The printer may only get to ${formatNumber(hottestFor(printer, name))} °C.' : null),
        });
    final made = MyFilament(id: newOwnId(), name: _name('My filament'), base: base.id, baseName: base.name, numbers: {for (final change in answer.changes) change.name: (change.to as num).toDouble()});
    return (_) => AiNewProfileScreen(slicer: _slicer, made: made, usual: usual, changes: answer.changes);
  }

  Widget Function(BuildContext) _printer(AiAnswer answer, PrinterDetails base) {
    const words = {'shape': kPlateShapes, 'zero': kZeroPoints};
    checkAnswer(answer, job: _job, printer: base.name, filament: '', refuse: (changes) => {
          for (final MapEntry(key: name, value: to) in changes.entries)
            name: words[name] != null
                ? (words[name]!.any((word) => word.value == to) ? null : 'Choose one of ${words[name]!.map((word) => word.value).join(', ')}.')
                : !kMyPrinterRanges.containsKey(name)
                    ? 'A printer of your own has no such number.'
                    : to is! num
                        ? 'It takes a number.'
                        : checkProfileNumber(kMyPrinterRanges, name, to.toDouble()),
        });
    final said = {for (final change in answer.changes) change.name: change.to}, plate = plateOf(base), was = printerNumbers(base);
    final round = said.containsKey('shape') ? said['shape'] == 'round' : plate.round;
    final numbers = {
      for (final MapEntry(key: name, value: range) in kMyPrinterRanges.entries)
        if ((said[name] as num?)?.toDouble() ?? was[name]?.clamp(range.low, range.high) case final number?) name: number,
    };
    if (round) {
      // One size across, whichever of the two was given.
      if (!said.containsKey('width_mm') && said.containsKey('depth_mm')) numbers['width_mm'] = numbers['depth_mm']!;
      if (!said.containsKey('depth_mm')) numbers['depth_mm'] = numbers['width_mm']!;
    }
    final made = MyPrinter(
      id: newOwnId(),
      name: _name('My printer'),
      base: base.id,
      baseName: base.name,
      round: round,
      zeroInCentre: said.containsKey('zero') ? said['zero'] == 'centre' : plate.zeroInCentre,
      numbers: numbers,
    );
    return (_) => AiNewProfileScreen(slicer: _slicer, made: made, usual: {'shape': plate.round ? 'round' : 'rectangle', 'zero': plate.zeroInCentre ? 'centre' : 'corner', ...was}, changes: answer.changes);
  }

  /// Never the AI's: only what the user typed.
  String _name(String otherwise) => checkProfileName(_wanted.text) == null ? _wanted.text : otherwise;

  Future<void> _refuse(String why) async {
    if (!mounted) return;
    setState(() => _busy = null);
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        key: const ValueKey('ai-refused'),
        title: const Text("This answer can't be used"),
        scrollable: true,
        content: Text(why),
        actions: [FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('OK'))],
      ),
    );
  }

  void _say(String text) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  // ---------------------------------------------------------------------------------------------- the screen

  Future<void> _chooseBase() async {
    final id = _job == AiJob.printer
        ? await pickPrinter(context, printers: _slicer.printers, chosen: _base)
        : await pickFilament(context, filaments: [..._theirs], chosen: _base);
    if (id != null && mounted) setState(() => _base = id);
  }

  Future<void> _setUpProvider() async {
    await pushHomeRoute<void>(context, (_) => const AiProviderSettingsScreen());
    await _loadProvider();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _slicer,
        builder: (context, _) {
          final theme = Theme.of(context), missing = _missing, free = _busy == null, can = free && missing == null;
          Widget heading(String text) => Padding(padding: const EdgeInsets.only(top: 24, bottom: 4), child: Semantics(header: true, child: Text(text, style: theme.textTheme.titleMedium)));
          return Scaffold(
            appBar: AppBar(toolbarHeight: 48, title: const Text('Ask an AI')),
            body: SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(switch (_job) {
                          AiJob.tune => 'It suggests other settings for what is on this plate: ${_slicer.printer?.name}, ${_slicer.filament?.name}. You see each one, and try them, before they are used.',
                          AiJob.filament => 'It suggests the numbers for your filament. You see each one, and can change it, before it is kept.',
                          AiJob.printer => 'It suggests the numbers for your printer. An AI can be wrong about them, so you check each one against the printer before it is kept.',
                        }),
                        const SizedBox(height: 12),
                        if (_job != AiJob.tune) ...[
                          TextField(
                            key: const ValueKey('ai-wanted'),
                            controller: _wanted,
                            enabled: free,
                            maxLength: kLongestName,
                            decoration: InputDecoration(
                              labelText: _job == AiJob.printer ? 'Your printer: maker and model' : 'Your filament: maker, kind and name',
                              errorText: _wanted.text.isEmpty ? null : checkProfileName(_wanted.text),
                              border: const OutlineInputBorder(),
                              isDense: true,
                            ),
                            onChanged: (_) => setState(() {}),
                          ),
                          ListTile(
                            key: const ValueKey('ai-base'),
                            contentPadding: EdgeInsets.zero,
                            title: Text(_baseName == null ? 'Choose the one most like it' : 'Based on $_baseName'),
                            subtitle: Text(_job == AiJob.printer ? 'Choose the one most like yours. Its start and end code is used, and an AI cannot change that.' : 'Choose the one most like yours.'),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: free ? _chooseBase : null,
                          ),
                          const SizedBox(height: 8),
                        ],
                        TextField(
                          key: const ValueKey('ai-wish'),
                          controller: _wish,
                          enabled: free,
                          maxLength: 500,
                          minLines: 2,
                          maxLines: 5,
                          decoration: InputDecoration(
                            labelText: _job == AiJob.tune ? 'What matters to you?' : 'Anything else it should know?',
                            hintText: _job == AiJob.tune ? 'A bracket for outdoors. Strong; looks don\'t matter.' : null,
                            border: const OutlineInputBorder(),
                          ),
                          onChanged: (_) => setState(() {}),
                        ),
                        if (_job == AiJob.tune) ...[
                          heading('What may it see of your design?'),
                          const Text('The size, volume and overhangs of each part always go along, without its name.'),
                          SwitchListTile(
                            key: const ValueKey('ai-with-pictures'),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Pictures of the parts'),
                            value: _withPictures,
                            onChanged: free ? (on) => setState(() => _withPictures = on) : null,
                          ),
                          SwitchListTile(
                            key: const ValueKey('ai-with-model'),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('The 3D model itself'),
                            subtitle: const Text('Only in the zip for another AI app. Whoever has the zip can copy or print the part.'),
                            value: _withModels,
                            onChanged: free ? (on) => setState(() => _withModels = on) : null,
                          ),
                        ],
                        if (_problem case final problem?) Padding(padding: const EdgeInsets.only(top: 8), child: SlicerMessage(key: const ValueKey('ai-problem'), bad: true, text: problem)),
                        if (_busy case final busy?)
                          Padding(
                            key: const ValueKey('ai-busy'),
                            padding: const EdgeInsets.only(top: 12),
                            child: Row(
                              children: [
                                const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                                const SizedBox(width: 12),
                                Expanded(child: Text(busy)),
                                if (busy.startsWith('Waiting')) TextButton(key: const ValueKey('ai-stop'), onPressed: _stopWaiting, child: const Text('Stop waiting')),
                              ],
                            ),
                          ),
                        if (missing != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(missing, key: const ValueKey('ai-missing'), style: theme.textTheme.bodySmall)),
                        heading('Here in the app'),
                        if (_hasProvider) ...[
                          Text('You see everything that goes to $_providerName first.'),
                          const SizedBox(height: 8),
                          FilledButton.icon(key: const ValueKey('ai-send'), onPressed: can && _ready ? _send : null, icon: const Icon(Icons.auto_awesome_outlined), label: const Text('See what is sent')),
                        ] else ...[
                          const Text('No AI is set up in this app yet. The way below needs none.'),
                          const SizedBox(height: 8),
                          OutlinedButton(key: const ValueKey('ai-set-up'), onPressed: free && _ready ? _setUpProvider : null, child: const Text('Set one up')),
                        ],
                        heading('With another AI app'),
                        const Text('1. Give it a zip with the request.'),
                        const SizedBox(height: 8),
                        OutlinedButton.icon(key: const ValueKey('ai-share'), onPressed: can ? _share : null, icon: const Icon(Icons.folder_zip_outlined), label: const Text('Share with AI')),
                        const SizedBox(height: 16),
                        const Text('2. Bring its answer back: the file slicer_profile.json, or its whole reply, copied.'),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 12,
                          runSpacing: 8,
                          children: [
                            OutlinedButton.icon(key: const ValueKey('ai-import'), onPressed: can ? _fromFile : null, icon: const Icon(Icons.file_open_outlined), label: const Text('Import profile')),
                            OutlinedButton.icon(key: const ValueKey('ai-paste'), onPressed: can ? _paste : null, icon: const Icon(Icons.content_paste), label: const Text('Paste')),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      );
}

/// All that would go out, to be read first. True when the user agrees.
class AiPreviewScreen extends StatelessWidget {
  const AiPreviewScreen({super.key, required this.title, required this.texts, required this.pictures, required this.others, required this.yes, required this.icon, this.note});

  final String title;

  /// Each with its name.
  final List<(String, String)> texts;
  final List<Uint8List> pictures;

  /// What cannot be shown here, in words.
  final List<String> others;
  final String? note;
  final String yes;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall?.copyWith(fontFamily: 'monospace');
    return Scaffold(
      appBar: AppBar(toolbarHeight: 48, title: Text(title)),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: ListView(
                    key: const ValueKey('ai-preview'),
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    children: [
                      const Text('This is all of it. There is no key, no address and no file name of yours in it.'),
                      if (note case final note?) Padding(padding: const EdgeInsets.only(top: 8), child: Text(note)),
                      if (pictures.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [for (final png in pictures) Image.memory(png, width: 160, height: 85, fit: BoxFit.contain, gaplessPlayback: true, semanticLabel: 'A picture of the part')],
                          ),
                        ),
                      for (final other in others) Padding(padding: const EdgeInsets.only(top: 12), child: Text(other)),
                      for (final (name, text) in texts) ...[
                        Padding(padding: const EdgeInsets.only(top: 16, bottom: 4), child: Text(name, style: Theme.of(context).textTheme.labelLarge)),
                        Container(
                          padding: const EdgeInsets.all(8),
                          color: Theme.of(context).colorScheme.surfaceContainerHigh,
                          child: SelectableText(text, style: small),
                        ),
                      ],
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Row(
                    children: [
                      TextButton(key: const ValueKey('ai-no'), onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
                      const SizedBox(width: 12),
                      Expanded(child: FilledButton.icon(key: const ValueKey('ai-yes'), onPressed: () => Navigator.of(context).pop(true), icon: Icon(icon), label: Text(yes))),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
