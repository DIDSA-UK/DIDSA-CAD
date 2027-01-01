/// "Describe or show a section": words, a picture or a data sheet go to the AI provider the user has set up, or by hand to one they use
/// elsewhere; back comes a plan with one 2D sketch, which the user sees with its sizes before it is kept.
library;

import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../ai/ai_image_prepare.dart';
import '../ai/ai_plan.dart';
import '../ai/ai_plan_detection.dart';
import '../ai/ai_provider.dart';
import '../ai/ai_provider_preferences.dart';
import '../api/fabrication_api.dart';
import '../api/sketch_api_client.dart' show ApiException;
import '../slicer/slicer_files.dart' show canSharePrintFiles, pickSmallText;
import 'keep_section.dart';
import 'own_sections.dart';

/// What the AI is told. The plan's shape is that of the AI screen (`ai_scoping_prompt.dart`), cut down to one sketch.
const String sectionDrawingPrompt = '''
You draw the cross-section of a section - a profile that is cut to length, such as an aluminium extrusion - as one 2D sketch.

Answer with, in this order:
1. A line "Name: " and a short name for the section (at most 40 characters).
2. One or two sentences: what you drew, and every size you assumed or could not read.
3. One fenced json block holding the plan: {"version": 1, "steps": [ ... ]}.
If something you cannot do without is missing (the overall size, for one), ask one short question instead and give no JSON.

Units are millimetres. x is the section's width, y its height, upwards. Draw it the way up it is usually held. Take sizes from the words,
the picture or the data sheet; where a size is written, do not measure the picture by eye; say which sizes are estimates.

The plan has exactly one step {"local_id": "s", "kind": "sketch", "plane": "XY"}, followed by steps of these kinds only, each with
"sketch_feature_id": "s" and its own "local_id". A point is named by the local_id of its sketch_point step, which comes before it is used.
- sketch_point: {local_id, kind, sketch_feature_id, x, y}
- sketch_line: {local_id, kind, sketch_feature_id, start_point_id, end_point_id}
- sketch_arc: {local_id, kind, sketch_feature_id, center_point_id, start_point_id, end_point_id}. It always runs COUNTER-CLOCKWISE from
  start to end around the centre; give the two ends the other way round for the other arc.
- sketch_circle: {local_id, kind, sketch_feature_id, center_point_id, radius}
- sketch_ellipse: {local_id, kind, sketch_feature_id, center_point_id, major_point_id, minor_radius}
- sketch_polygon: {local_id, kind, sketch_feature_id, center_point_id, first_vertex_point_id, sides}
- sketch_slot: {local_id, kind, sketch_feature_id, center1_point_id, center2_point_id, radius}
- sketch_rectangle: {local_id, kind, sketch_feature_id, corner_point_ids: [4 point ids in order]}

The drawing is one closed outside outline, with any holes as closed shapes inside it. Shapes must not cross or touch each other or
themselves, nothing may lie inside a hole, and no line may be drawn twice. Lines and arcs that meet share the same point. A rounded corner
is two lines that stop short of it and an arc between them, not a circle laid over a sharp corner.
''';

/// Stands in for the provider set up in the app. Set by tests.
@visibleForTesting
AiProvider? sectionAiProviderForTest;

/// A picture or data sheet the user adds.
typedef SectionEvidence = ({String name, AiImageAttachment file});

/// The most of a data sheet that can be sent: a request to a provider takes 32 MB, and base64 adds a third.
const int _mostPdf = 20 * 1024 * 1024;

/// Asks for pictures and data sheets. Throws a [FormatException] with the reason for one that can not be taken. Replaced by tests.
@visibleForTesting
Future<List<SectionEvidence>> Function() pickSectionEvidence = () async {
  final picked = await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['jpg', 'jpeg', 'png', 'webp', 'heic', 'pdf']);
  return [
    for (final file in picked)
      if ((file.extension ?? '').toLowerCase() == 'pdf')
        (name: file.name, file: await _pdf(file.path, file.readAsBytes, file.name))
      else
        (name: file.name, file: await prepareAiImage(path: file.path, read: file.readAsBytes, extension: file.extension ?? '')),
  ];
};

Future<AiImageAttachment> _pdf(String? path, Future<Uint8List> Function() read, String name) async {
  final bytes = path != null ? await File(path).readAsBytes() : await read();
  if (bytes.length > _mostPdf) {
    throw FormatException('"$name" is too large to send (more than 20 MB). Send a picture of the page instead.');
  }
  return AiImageAttachment(bytes: bytes, mimeType: 'application/pdf');
}

/// The section that was kept, or null.
Future<OwnSection?> showDescribeSection(BuildContext context, {required FabricationApi api}) => showDialog<OwnSection>(
      context: context,
      // A tap beside it must not throw the conversation away.
      barrierDismissible: false,
      builder: (_) => _Describe(api: api),
    );

class _Describe extends StatefulWidget {
  const _Describe({required this.api});

  final FabricationApi api;

  @override
  State<_Describe> createState() => _DescribeState();
}

class _DescribeState extends State<_Describe> {
  final TextEditingController _words = TextEditingController();
  final TextEditingController _pasted = TextEditingController();
  List<SectionEvidence> _files = const [];
  final List<AiChatMessage> _transcript = [];

  AiProvider? _provider;
  bool _loaded = false;
  bool _busy = false;

  /// The user asked to take it to another AI. Without a provider there is no other way.
  bool _byHand = false;

  /// What the AI said when it gave no plan that could be used.
  String? _answer;
  String? _error;

  /// Why the AI's plan was no section: can be sent back to it.
  String? _refusal;

  bool get _handOff => _byHand || _provider == null;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    var provider = sectionAiProviderForTest;
    if (provider == null) {
      await AiProviderPreferences.load();
      if (AiProviderPreferences.isActiveProviderConfigured) provider = AiProviderPreferences.active;
    }
    if (mounted) {
      setState(() {
        _provider = provider;
        _loaded = true;
      });
    }
  }

  @override
  void dispose() {
    _words.dispose();
    _pasted.dispose();
    super.dispose();
  }

  bool get _anything => _words.text.trim().isNotEmpty || _files.isNotEmpty;

  Future<void> _attach() async {
    setState(() => _busy = true);
    String? error;
    var picked = const <SectionEvidence>[];
    try {
      picked = await pickSectionEvidence();
    } on FormatException catch (e) {
      error = e.message;
    } catch (e) {
      error = 'The file could not be read: $e';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _files = [..._files, ...picked];
      _error = error;
    });
  }

  // --- The AI set up in the app ---

  Future<void> _ask([String? correction]) async {
    final provider = _provider!;
    // The files go with the first message, and stay in the conversation.
    final first = _transcript.isEmpty;
    if (first && _files.any((f) => f.file.mimeType == 'application/pdf') && !provider.capabilities.supportsPdf) {
      return setState(() => _error = 'The AI set up here can not read a PDF. Show it a picture of the page, or use another AI.');
    }
    if (first && _files.any((f) => f.file.mimeType != 'application/pdf') && !provider.capabilities.supportsVision) {
      return setState(() => _error = 'The AI set up here can not read pictures. Describe the section in words, or use another AI.');
    }
    // What is typed goes with a refusal that is sent back.
    final said = [if (correction != null) correction, _words.text.trim()].where((s) => s.isNotEmpty).join('\n');
    final message = AiChatMessage(
      role: AiMessageRole.user,
      text: said.isEmpty ? 'Draw the section shown.' : said,
      images: first ? [for (final f in _files) f.file] : const [],
    );
    setState(() {
      _busy = true;
      _error = null;
      _refusal = null;
    });
    final String reply;
    try {
      reply = (await provider.sendScopingTurn([..._transcript, message], systemPrompt: sectionDrawingPrompt)).assistantText;
    } on AiProviderException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.message;
        });
      }
      return;
    }
    if (!mounted) return;
    _transcript
      ..add(message)
      ..add(AiChatMessage(role: AiMessageRole.assistant, text: reply));
    if (_words.text.trim() case final words when words.isNotEmpty) _said.add(words);
    _words.clear();
    await _read(reply);
  }

  // --- An AI elsewhere ---

  /// What the user wrote to the AI set up in the app: another one knows nothing of that conversation.
  final List<String> _said = [];

  String get _request => [..._said, _words.text.trim()].where((s) => s.isNotEmpty).join('\n');

  String get _package => '$sectionDrawingPrompt\n## The request\n\n'
      '${_request.isEmpty ? 'Draw the section shown.' : _request}\n'
      '${_files.isEmpty ? '' : '\nThe picture or data sheet goes with this message.\n'}';

  Future<void> _copy(String text, String said) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) setState(() => _error = said);
  }

  /// What was in the field when the request last went to another AI: not to be sent there again with a refusal.
  String _sentByHand = '';

  Future<void> _share() async {
    _sentByHand = _words.text.trim();
    try {
      final folder = await getTemporaryDirectory();
      final request = File('${folder.path}/didsa-section-request.md');
      await request.writeAsString(_package);
      await SharePlus.instance.share(ShareParams(
        files: [
          XFile(request.path),
          for (final f in _files) XFile.fromData(f.file.bytes, mimeType: f.file.mimeType, name: f.name),
        ],
        subject: 'DIDSA-CAD: draw a section',
      ));
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not share: $e');
    }
  }

  Future<void> _open() async {
    try {
      final text = await pickSmallText(most: 1024 * 1024, tooLarge: 'This file is too large to be an answer.');
      if (text != null && mounted) await _read(text);
    } on FormatException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = 'The file could not be read: $e');
    }
  }

  // --- The answer ---

  static final RegExp _name = RegExp(r'^[ \t#*]*Name\**:\**[ \t]*(.+?)[ \t*]*$', multiLine: true);

  /// What the answer says besides its name and its JSON.
  static String _notes(String reply) {
    var text = reply.replaceAll(RegExp(r'```[\s\S]*?```'), '').replaceAll(_name, '');
    final from = text.indexOf('{'), to = text.lastIndexOf('}');
    if (from >= 0 && to > from && text.substring(from, to).contains('"steps"')) text = text.replaceRange(from, to + 1, '');
    return text.trim();
  }

  Future<void> _read(String reply) async {
    final AiGenerationPlan? plan = detectPlanInAssistantText(reply);
    final notes = _notes(reply);
    if (plan == null) {
      final broken = reply.contains('"steps"');
      setState(() {
        _busy = false;
        _answer = broken ? notes : reply.trim();
        _error = broken ? 'The plan in the answer could not be read.' : null;
        _refusal = broken ? 'The plan could not be read: check its JSON and its kinds of step.' : null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _answer = null;
      _error = null;
      _refusal = null;
    });
    final SectionOutline outline;
    try {
      outline = await widget.api.outlineFromPlan(plan.toJson());
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _answer = notes;
          _error = e.message;
          _refusal = e.statusCode == 422 ? e.message : null;
        });
      }
      return;
    }
    if (!mounted) return;
    // The bar must not run on behind the dialog.
    setState(() => _busy = false);
    final name = _name.firstMatch(reply)?.group(1) ?? 'Section';
    final kept = await showKeepSection(context,
        api: widget.api,
        outline: outline,
        name: name.length > 60 ? name.substring(0, 60) : name,
        notes: notes,
        aiDrawn: true);
    if (!mounted) return;
    if (kept != null) return Navigator.of(context).pop(kept);
    setState(() => _answer = 'Not kept. Say what is wrong and ask again.');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final idle = _loaded && !_busy;
    return AlertDialog(
      title: const Text('Describe or show a section'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_loaded && _provider == null) ...[
                const Text(
                  'No AI is set up in this app (the AI screen has its settings). Hand the request to an AI you use elsewhere and bring its '
                  'answer back here.',
                  key: ValueKey('describe-no-provider'),
                ),
                const SizedBox(height: 8),
              ],
              if (_answer case final answer? when answer.isNotEmpty) ...[
                Text(answer, key: const ValueKey('describe-answer')),
                const SizedBox(height: 8),
              ],
              TextField(
                key: const ValueKey('describe-words'),
                controller: _words,
                minLines: 2,
                maxLines: 5,
                decoration: InputDecoration(
                  labelText: _transcript.isEmpty ? 'What is it?' : 'Your answer, or what to change',
                  hintText: '40x40 slotted aluminium profile, 8 mm slot',
                  alignLabelWithHint: true,
                  border: const OutlineInputBorder(),
                ),
                onChanged: (_) => setState(() {}),
              ),
              Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final (i, f) in _files.indexed)
                    InputChip(
                      key: ValueKey('describe-file-$i'),
                      label: Text(f.name),
                      // Sent ones stay in the conversation.
                      onDeleted: _transcript.isEmpty ? () => setState(() => _files = [..._files]..removeAt(i)) : null,
                    ),
                  if (_transcript.isEmpty)
                    TextButton.icon(
                      key: const ValueKey('describe-attach'),
                      onPressed: idle ? () => unawaited(_attach()) : null,
                      icon: const Icon(Icons.attach_file, size: 18),
                      label: const Text('Add a picture or data sheet'),
                    ),
                ],
              ),
              if (_busy) const LinearProgressIndicator(),
              if (_error case final error?) ...[
                const SizedBox(height: 8),
                Text(error, key: const ValueKey('describe-error'), style: TextStyle(color: theme.colorScheme.error)),
              ],
              if (_refusal case final refusal?)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    key: const ValueKey('describe-fix'),
                    onPressed: !idle
                        ? null
                        : () {
                            final back = 'The app could not use that. $refusal Give the whole corrected plan.';
                            final typed = _words.text.trim() == _sentByHand ? '' : _words.text.trim();
                            unawaited(_handOff
                                ? _copy(typed.isEmpty ? back : '$back\n$typed', 'Copied. Paste it into that chat.')
                                : _ask(back));
                          },
                    child: Text(_handOff ? 'Copy that to send back' : 'Send that back to the AI'),
                  ),
                ),
              const SizedBox(height: 8),
              if (!_handOff)
                Wrap(
                  spacing: 8,
                  children: [
                    FilledButton(
                      key: const ValueKey('describe-ask'),
                      onPressed: idle && _anything ? () => unawaited(_ask()) : null,
                      child: const Text('Ask the AI'),
                    ),
                    TextButton(
                      key: const ValueKey('describe-handoff'),
                      onPressed: idle ? () => setState(() => _byHand = true) : null,
                      child: const Text('Use another AI'),
                    ),
                  ],
                )
              else if (_loaded) ...[
                Wrap(
                  spacing: 8,
                  children: [
                    FilledButton.tonal(
                      key: const ValueKey('describe-copy'),
                      onPressed: idle && (_anything || _said.isNotEmpty)
                          ? () {
                              _sentByHand = _words.text.trim();
                              unawaited(_copy(
                                  _package,
                                  _files.isEmpty
                                      ? 'Copied. Paste it into the other chat.'
                                      : 'Copied. Paste it into the other chat, and add the picture or data sheet there.'));
                            }
                          : null,
                      child: const Text('Copy the request'),
                    ),
                    if (canSharePrintFiles)
                      TextButton(
                        key: const ValueKey('describe-share'),
                        onPressed: idle && (_anything || _said.isNotEmpty) ? () => unawaited(_share()) : null,
                        child: const Text('Share'),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('describe-pasted'),
                  controller: _pasted,
                  minLines: 2,
                  maxLines: 5,
                  decoration: const InputDecoration(labelText: 'Paste its answer here', alignLabelWithHint: true, border: OutlineInputBorder()),
                  onChanged: (_) => setState(() {}),
                ),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      key: const ValueKey('describe-read'),
                      onPressed: idle && _pasted.text.trim().isNotEmpty ? () => unawaited(_read(_pasted.text)) : null,
                      child: const Text('Read the answer'),
                    ),
                    TextButton(
                      key: const ValueKey('describe-open'),
                      onPressed: idle ? () => unawaited(_open()) : null,
                      child: const Text('Open a file'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(key: const ValueKey('describe-close'), onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
      ],
    );
  }
}
