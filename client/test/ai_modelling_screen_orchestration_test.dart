import 'dart:convert';

import 'package:archive/archive.dart' show Archive, ArchiveFile, ZipEncoder;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:didsa_cad_client/ai/ai_modelling_screen.dart';
import 'package:didsa_cad_client/ai/ai_provider.dart';
import 'package:didsa_cad_client/ai/ai_scoping_prompt.dart';
import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/assembly/assembly_lens.dart';
import 'package:didsa_cad_client/storage/file_handle.dart';
import 'package:didsa_cad_client/storage/project_root.dart';
import 'package:didsa_cad_client/storage/storage_service.dart';
import 'package:didsa_cad_client/viewport3d/part_screen.dart';

class _FakeAiProvider implements AiProvider {
  final Future<AiTurnResult> Function(List<AiChatMessage> transcript, String? systemPrompt) handler;

  _FakeAiProvider(this.handler);

  @override
  AiProviderCapabilities get capabilities =>
      const AiProviderCapabilities(supportsStructuredOutput: true, supportsVision: false);

  @override
  Future<AiTurnResult> sendScopingTurn(List<AiChatMessage> transcript, {String? systemPrompt}) =>
      handler(transcript, systemPrompt);

  @override
  Future<String> extractImageDescription(List<AiImageAttachment> images) => throw UnimplementedError();

  @override
  Future<String> askAboutImages(List<AiImageAttachment> images, String prompt) => throw UnimplementedError();
}

/// A minimal in-memory [StorageService] - `listFiles`/`resolve`/`writeFile`
/// cover Phase D's own orchestration path (`nextAvailablePartName` +
/// `showRelativePathPromptDialog`'s own collision check +
/// `AssemblyDocumentClient.savePart`); `readFile` covers Phase E's own
/// `add_component` steps reading a just-saved part's file straight back
/// (`AiAddComponentStep`'s own `storage.resolve` + `storage.readFile` call,
/// never HTTP - see `ai_plan_translator.dart`). Every other method throws if
/// reached, the same "fail loud on an unexpected call" posture
/// `ai_plan_translator_test.dart`'s own `_FakeStorageService` already uses.
class _FakeStorageService with FileByFileCommit implements StorageService {
  final Map<String, Uint8List> writtenFiles = {};

  @override
  Future<List<String>> listFiles(ProjectRoot root, {String? extensionFilter}) async => writtenFiles.keys.toList();

  @override
  Future<FileHandle> renameFile(ProjectRoot root, String relativePath, String newFileName) =>
      throw UnimplementedError();

  @override
  Future<FileHandle?> resolve(ProjectRoot root, String relativePath) async {
    if (!writtenFiles.containsKey(relativePath)) return null;
    return DesktopFileHandle(root: root as DesktopProjectRoot, relativePath: relativePath, path: relativePath);
  }

  @override
  Future<FileHandle> writeFile(ProjectRoot root, String relativePath, Uint8List bytes, {int? baseVersion}) async {
    writtenFiles[relativePath] = bytes;
    return DesktopFileHandle(root: root as DesktopProjectRoot, relativePath: relativePath, path: relativePath);
  }

  @override
  Future<ProjectRoot?> lastUsedProjectRoot() => throw UnimplementedError();

  @override
  Future<ProjectRoot> pickOrCreateProjectRoot({String suggestedName = 'didsa/projects'}) => throw UnimplementedError();

  @override
  Future<Uint8List> readFile(FileHandle handle) async => writtenFiles[(handle as DesktopFileHandle).relativePath]!;

  @override
  Future<DateTime?> lastModified(FileHandle handle) => throw UnimplementedError();

  @override
  Future<bool> exists(FileHandle handle) => throw UnimplementedError();
}

const _manifestText = '''
I found two distinct parts.
```json
{"kind": "part_manifest", "parts": [
  {"name": "Mounting Plate", "type_prefix": "PLATE", "summary": "60x40x10mm plate"},
  {"name": "Support Tube", "type_prefix": "TUBE", "summary": "40mm OD tube"}
]}
```''';

const _onePartPlanText = '''
Here is the plan.
```json
{"version": 1, "steps": [
  {"local_id": "sk1", "kind": "sketch", "plane": "XY"},
  {"local_id": "p1", "kind": "sketch_point", "sketch_feature_id": "sk1", "x": 0, "y": 0},
  {"local_id": "p2", "kind": "sketch_point", "sketch_feature_id": "sk1", "x": 60, "y": 0},
  {"local_id": "p3", "kind": "sketch_point", "sketch_feature_id": "sk1", "x": 60, "y": 40},
  {"local_id": "p4", "kind": "sketch_point", "sketch_feature_id": "sk1", "x": 0, "y": 40},
  {"local_id": "r1", "kind": "sketch_rectangle", "sketch_feature_id": "sk1", "corner_point_ids": ["p1", "p2", "p3", "p4"]},
  {"local_id": "f1", "kind": "extrude", "sketch_feature_id": "sk1", "extrude_type": "boss", "start_distance": 0, "end_distance": 10}
]}
```''';

/// Phase E's own assembly plan - an `add_component` step per part saved by
/// the two preceding cycles, referencing the exact `relative_path`s those
/// cycles' own save-confirm dialogs produce below (`PLATE_001.didsa`/
/// `TUBE_001.didsa`). No `mate` step here - `_runAssemblyCycle` treats
/// `add_component`/`mate` identically (both are ordinary `PlanStep`s,
/// unchanged from Phase D's own translator call), so this keeps the fixture
/// backend small without weakening what this test actually exercises: the
/// orchestration wiring from "all parts saved" through a real assembly
/// create/execute/save/open cycle.
const _assemblyPlanText = '''
Here is the assembly plan.
```json
{"version": 1, "steps": [
  {"local_id": "ac1", "kind": "add_component", "relative_path": "PLATE_001.didsa"},
  {"local_id": "ac2", "kind": "add_component", "relative_path": "TUBE_001.didsa"}
]}
```''';

/// A [MockClient] handler covering every real HTTP call a full Phases D+E
/// orchestration run makes - mirrors `ai_modelling_screen_test.dart`'s own
/// `realPlanHandler`, but mints a genuinely unique Part id per `createPart`
/// call (Phase D creates one real Part per manifest entry plus one more for
/// Phase E's own assembly, never reusing `part-1` the way the single-part
/// fixture always does). `/document/export/native` is part-id-aware (each
/// saved file's bytes carry *that* part's own real id, the way
/// `AiAddComponentStep`'s own `mergeComponentIntoDocument` call requires
/// when it later reads a saved part's file back) and `/document/import
/// /native` covers `add_component`'s own merge-and-replace call.
/// `ai-plan/validate` echoes back whichever `local_id`s the request body
/// actually names, since each part's plan and the assembly's own plan use
/// different step sets.
Future<http.Response> Function(http.Request) _fullOrchestrationHandler() {
  var partCount = 0;
  var pointCount = 0;
  return (request) async {
    final path = request.url.path;
    if (path == '/document/parts' && request.method == 'POST') {
      partCount++;
      return http.Response(jsonEncode({'id': 'part-$partCount', 'name': 'part', 'feature_ids': []}), 201);
    }
    if (path.endsWith('/ai-plan/validate')) {
      final body = request.body.isEmpty ? <String, dynamic>{} : jsonDecode(request.body) as Map<String, dynamic>;
      final steps = ((body['steps'] as List?) ?? []).cast<Map<String, dynamic>>();
      return http.Response(
        jsonEncode({
          'results': [
            for (final step in steps) {'local_id': step['local_id'], 'ok': true, 'warnings': [], 'error': null},
          ],
        }),
        200,
      );
    }
    if (RegExp(r'^/document/parts/part-\d+/features/sketch$').hasMatch(path)) {
      return http.Response(
        jsonEncode({'type': 'sketch', 'id': 'feat-sk-$partCount', 'locked': false, 'sketch_id': 'sketch-$partCount'}),
        201,
      );
    }
    if (RegExp(r'^/sketch/sketches/sketch-\d+/points$').hasMatch(path)) {
      pointCount++;
      return http.Response(jsonEncode({'id': 'point-$pointCount', 'x': 0.0, 'y': 0.0}), 201);
    }
    if (RegExp(r'^/sketch/sketches/sketch-\d+/rectangles$').hasMatch(path)) {
      return http.Response(
        jsonEncode({
          'id': 'rect-$partCount',
          'corner_point_ids': ['point-1', 'point-2', 'point-3', 'point-4'],
          'line_ids': ['line-1', 'line-2', 'line-3', 'line-4'],
          'axis_aligned': true,
        }),
        201,
      );
    }
    if (RegExp(r'^/document/parts/part-\d+/extrude-features$').hasMatch(path)) {
      return http.Response(
        jsonEncode({
          'type': 'extrude',
          'id': 'feat-extrude-$partCount',
          'locked': false,
          'sketch_feature_id': 'feat-sk-$partCount',
          'extrude_type': 'boss',
          'start_distance': 0.0,
          'end_distance': 10.0,
          'target_body_ids': [],
        }),
        201,
      );
    }
    if (path == '/document/export/native') {
      final partId = request.url.queryParameters['part_id'] ?? 'part-$partCount';
      return http.Response(
        jsonEncode({
          'schema_version': 2,
          'document': {
            'id': 'doc-$partId',
            'root_part_id': partId,
            'parts': [
              {'id': partId, 'occurrences': []},
            ],
          },
          'sketches': [],
        }),
        200,
      );
    }
    if (path == '/document/import/native' && request.method == 'POST') {
      return http.Response(
        jsonEncode({
          'document_id': 'doc-merged',
          'part_ids': ['part-$partCount', 'part-1', 'part-2'],
        }),
        200,
      );
    }
    return http.Response('not found', 404);
  };
}

/// The backend session at "Open Assembly" when an earlier Assembly-mode run is still in it (bug report 2026-12-18): that run's
/// "Assembly" (`old-asm`, placing `old-part`) and its first part as the root, then this run's parts and assembly.
const Map<String, dynamic> _sessionWithAnEarlierRun = {
  'schema_version': 2,
  'hidden_feature_ids': ['old-feature'],
  'document': {
    'id': 'doc-session',
    'root_part_id': 'old-part',
    'parts': [
      {'id': 'old-part', 'name': 'Mounting Plate', 'occurrences': []},
      {
        'id': 'old-asm',
        'name': 'Assembly',
        'occurrences': [
          {'id': 'occ-old', 'resolved_part_id': 'old-part'},
        ],
      },
      {'id': 'part-1', 'name': 'Mounting Plate', 'occurrences': []},
      {'id': 'part-2', 'name': 'Support Tube', 'occurrences': []},
      {
        'id': 'part-3',
        'name': 'Assembly',
        'occurrences': [
          {'id': 'occ-1', 'resolved_part_id': 'part-1'},
          {'id': 'occ-2', 'resolved_part_id': 'part-2'},
        ],
      },
    ],
  },
  'sketches': [],
};

/// Multi-part/assembly overhaul, Phases D+E
/// (`docs/ai-modelling/13-multi-part-assembly-overhaul.md`): the N
/// sequential single-Part orchestration cycle - manifest detection, the
/// confirm-parts panel, per-part generate+save - followed by Phase E's own
/// one further assembly create/execute/save/open cycle once every part is
/// saved. Kept in its own file (mirrors `ai_modelling_screen_mode_toggle_test
/// .dart`'s own reasoning), since a real end-to-end orchestration run needs
/// a much larger fake backend/storage fixture than any existing test in
/// `ai_modelling_screen_test.dart` sets up.
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });
  mateTurnTests();
  importedMatesTests();
  completenessTests();
  matesRepairTests();
  importedSubAssemblyTests();
  planPanelNamingTests();

  testWidgets('a part_manifest reply shows the confirm panel with one editable row per part', (tester) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final provider = _FakeAiProvider((_, __) async => const AiTurnResult(assistantText: _manifestText));
    final storage = _FakeStorageService();
    await tester.pumpWidget(
      MaterialApp(
        home: AiModellingScreen(provider: provider, storageService: storage, projectRoot: const DesktopProjectRoot('/tmp/project')),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();

    expect(find.text('Found 2 part(s)'), findsOneWidget);
    expect(find.byKey(const Key('aiModellingManifestName_0')), findsOneWidget);
    expect(find.byKey(const Key('aiModellingManifestName_1')), findsOneWidget);
    final nameField = tester.widget<TextFormField>(find.byKey(const Key('aiModellingManifestName_0')));
    expect(nameField.controller!.text, 'Mounting Plate');
  });

  testWidgets('"Back to chat" from the confirm panel discards the manifest', (tester) async {
    final provider = _FakeAiProvider((_, __) async => const AiTurnResult(assistantText: _manifestText));
    final storage = _FakeStorageService();
    await tester.pumpWidget(
      MaterialApp(
        home: AiModellingScreen(provider: provider, storageService: storage, projectRoot: const DesktopProjectRoot('/tmp/project')),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('aiModellingManifestCancel')));
    await tester.pumpAndSettle();

    expect(find.text('Found 2 part(s)'), findsNothing);
    // Back in ordinary chat - the exchange that produced the manifest is
    // still visible in the transcript.
    expect(find.textContaining('A plate and a tube'), findsOneWidget);
  });

  testWidgets(
    'confirming generates and saves every part, then Phase E builds, saves and opens the assembly',
    (tester) async {
      // Bug report 2026-12-18 (W1): by "Open Assembly" the backend session also holds an earlier run (its own "Assembly" and part)
      // and its root is that earlier part, as Assembly mode leaves it. Open Assembly must import this run's tree only.
      var staleSession = false;
      final imported = <Map<String, dynamic>>[];
      final handler = _fullOrchestrationHandler();
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          if (staleSession && request.url.path == '/document/export/native' && request.url.queryParameters['part_id'] == null) {
            return http.Response(jsonEncode(_sessionWithAnEarlierRun), 200);
          }
          if (staleSession && request.url.path == '/document/import/native') {
            imported.add(jsonDecode(request.body) as Map<String, dynamic>);
          }
          return handler(request);
        }),
      );
      final sketchClient = SketchApiClient(httpClient: MockClient(_fullOrchestrationHandler()));
      final storage = _FakeStorageService();
      const root = DesktopProjectRoot('/tmp/project');

      var turnCount = 0;
      final provider = _FakeAiProvider((_, __) async {
        turnCount++;
        // Turn 1: the manifest. Turns 2-3: each part's own plan, in order.
        // Turn 4: the assembly plan, once `_finishPartOrchestration` kicks
        // off `_runAssemblyCycle` automatically.
        return AiTurnResult(
          assistantText: switch (turnCount) {
            1 => _manifestText,
            2 || 3 => _onePartPlanText,
            _ => _assemblyPlanText,
          },
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          home: AiModellingScreen(
            provider: provider,
            documentApi: client,
            sketchApi: sketchClient,
            storageService: storage,
            projectRoot: root,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Assembly'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
      await tester.tap(find.byKey(const Key('aiModellingSend')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
      await tester.pumpAndSettle();

      // W3: saved straight to the name confirmed on the plan panel - no dialog.
      expect(find.textContaining(' as…'), findsNothing);

      // W3: saved straight to the name confirmed on the plan panel - no dialog.
      expect(find.textContaining(' as…'), findsNothing);

      // Phase E: both parts are saved, so the assembly cycle starts on its own - no further tap needed - and saves
      // under the ASSEMBLY_### name from the plan panel.
      // W3: saved straight to the name confirmed on the plan panel - no dialog.
      expect(find.textContaining(' as…'), findsNothing);

      expect(find.text('Assembly ready'), findsOneWidget);
      expect(find.textContaining('ASSEMBLY_001'), findsOneWidget);
      expect(
        storage.writtenFiles.keys,
        containsAll(['PLATE_001.didsa', 'TUBE_001.didsa', 'ASSEMBLY_001.didsa']),
      );

      final dismissButton = tester.widget<FilledButton>(find.byKey(const Key('aiModellingOrchestrationDismiss')));
      expect(dismissButton.onPressed, isNotNull);

      // "Open Assembly" navigates straight into `PartScreen` with Assembly
      // lens already active, carrying every saved part's own relative path
      // through - `_openAssembly`'s own contract (mirrors
      // `_onOpenProjectPressed`'s existing `initialRelativePathByPartId`
      // convention). One bounded `pump` (not `pumpAndSettle`) is enough to
      // build the pushed route and inspect its constructor params, without
      // needing to also mock every endpoint the new screen's own
      // `_loadPart` would otherwise call.
      staleSession = true;
      await tester.tap(find.byKey(const Key('aiModellingOpenAssembly')));
      await tester.pump();
      await tester.pump();

      expect(imported, hasLength(1));
      final importedDocument = imported.single['document'] as Map<String, dynamic>;
      expect(importedDocument['root_part_id'], 'part-3');
      expect([for (final part in importedDocument['parts'] as List) (part as Map)['id']], unorderedEquals(['part-1', 'part-2', 'part-3']));
      expect(imported.single.containsKey('hidden_feature_ids'), isFalse);

      // `skipOffstage: false` - one bare `pump()` builds the pushed route
      // but doesn't run its page-transition animation to completion, so the
      // default `find.byType` (which only ever matches "onstage" - i.e.
      // fully transitioned-in - elements) misses it here even though it's
      // already mounted with every constructor param set.
      final pushedScreen = tester.widget<PartScreen>(find.byType(PartScreen, skipOffstage: false).last);
      expect(pushedScreen.initialPartId, 'part-3');
      expect(pushedScreen.initialLens, AssemblyLens.assembly);
      expect(pushedScreen.initialProjectRoot, root);
      expect(pushedScreen.initialRelativePathByPartId, {
        'part-1': 'PLATE_001.didsa',
        'part-2': 'TUBE_001.didsa',
        'part-3': 'ASSEMBLY_001.didsa',
      });
    },
  );

  // Review of W1 (bug report 2026-12-18): Open Assembly trims the session before it opens.
  group('Open Assembly trims safely', () {
    Future<List<Map<String, dynamic>>> runToReady(WidgetTester tester, Map<String, dynamic> Function() sessionAtOpen, void Function() onOpen) async {
      var opening = false;
      final imported = <Map<String, dynamic>>[];
      final handler = _fullOrchestrationHandler();
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          if (opening && request.url.path == '/document/export/native' && request.url.queryParameters['part_id'] == null) {
            return http.Response(jsonEncode(sessionAtOpen()), 200);
          }
          if (opening && request.url.path == '/document/import/native') {
            imported.add(jsonDecode(request.body) as Map<String, dynamic>);
          }
          return handler(request);
        }),
      );
      var turnCount = 0;
      final provider = _FakeAiProvider((_, __) async {
        turnCount++;
        return AiTurnResult(
          assistantText: switch (turnCount) {
            1 => _manifestText,
            2 || 3 => _onePartPlanText,
            _ => _assemblyPlanText,
          },
        );
      });
      await tester.pumpWidget(
        MaterialApp(
          home: AiModellingScreen(
            provider: provider,
            documentApi: client,
            sketchApi: SketchApiClient(httpClient: MockClient(_fullOrchestrationHandler())),
            storageService: _FakeStorageService(),
            projectRoot: const DesktopProjectRoot('/tmp/project'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Assembly'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
      await tester.tap(find.byKey(const Key('aiModellingSend')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
      await tester.pumpAndSettle();
      expect(find.text('Assembly ready'), findsOneWidget);
      opening = true;
      onOpen();
      return imported;
    }

    testWidgets('an assembly no longer in the session is not opened, and the session is not emptied', (tester) async {
      final imported = await runToReady(
        tester,
        () => {
          'schema_version': 2,
          'document': {
            'id': 'doc',
            'root_part_id': 'reopened',
            'parts': [
              {'id': 'reopened', 'name': 'Assembly', 'occurrences': []},
            ],
          },
          'sketches': [],
        },
        () {},
      );
      await tester.tap(find.byKey(const Key('aiModellingOpenAssembly')));
      await tester.pump();
      await tester.pump();

      expect(imported, isEmpty);
      expect(find.byType(PartScreen, skipOffstage: false), findsNothing);
      expect(find.textContaining('no longer open in the session'), findsOneWidget);
    });

    testWidgets('an export it cannot read still opens the assembly, untrimmed', (tester) async {
      final imported = await runToReady(tester, () => {'schema_version': 2, 'document': 'unexpected'}, () {});
      await tester.tap(find.byKey(const Key('aiModellingOpenAssembly')));
      await tester.pump();
      await tester.pump();

      expect(imported, isEmpty);
      expect(find.byType(PartScreen, skipOffstage: false), findsOneWidget);
    });

    testWidgets('a second tap while it trims does not trim or open again', (tester) async {
      final imported = await runToReady(tester, () => _sessionWithAnEarlierRun, () {});
      await tester.tap(find.byKey(const Key('aiModellingOpenAssembly')));
      await tester.tap(find.byKey(const Key('aiModellingOpenAssembly')), warnIfMissed: false);
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(imported, hasLength(1));
      expect(find.byType(PartScreen, skipOffstage: false), findsOneWidget);
    });
  });

  testWidgets('a validation failure on one part stops the whole run with a visible error, dismiss enabled',
      (tester) async {
    final client = DocumentApiClient(
      httpClient: MockClient((request) async {
        if (request.url.path == '/document/parts' && request.method == 'POST') {
          return http.Response(jsonEncode({'id': 'part-1', 'name': 'part', 'feature_ids': []}), 201);
        }
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return http.Response(
            jsonEncode({
              'results': [
                {
                  'local_id': 'sk1',
                  'ok': false,
                  'warnings': [],
                  'error': {'type': 'invalid_step_payload', 'message': 'bad plan'},
                },
              ],
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      }),
    );
    final storage = _FakeStorageService();
    const root = DesktopProjectRoot('/tmp/project');

    var turnCount = 0;
    final provider = _FakeAiProvider((_, __) async {
      turnCount++;
      return AiTurnResult(assistantText: turnCount == 1 ? _manifestText : _onePartPlanText);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: AiModellingScreen(provider: provider, documentApi: client, storageService: storage, projectRoot: root),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
    await tester.pumpAndSettle();

    expect(find.textContaining('Validation failed for "Mounting Plate"'), findsOneWidget);
    expect(find.textContaining('- step "'), findsWidgets, reason: 'the panel says which step failed and why');
    final dismissButton = tester.widget<FilledButton>(find.byKey(const Key('aiModellingOrchestrationDismiss')));
    expect(dismissButton.onPressed, isNotNull);
    // Gap-closure (`13-...md`'s own D-1): "Retry" is now offered alongside
    // "Dismiss" instead of stopping being the only way forward.
    expect(find.byKey(const Key('aiModellingOrchestrationRetry')), findsOneWidget);
    expect(storage.writtenFiles, isEmpty);
  });

  testWidgets('a long list of failed steps scrolls and leaves the buttons on a landscape phone',
      (tester) async {
    addTearDown(tester.view.reset);
    final client = DocumentApiClient(
      httpClient: MockClient((request) async {
        if (request.url.path == '/document/parts' && request.method == 'POST') {
          return http.Response(jsonEncode({'id': 'part-1', 'name': 'part', 'feature_ids': []}), 201);
        }
        if (request.url.path.endsWith('/ai-plan/validate')) {
          return http.Response(
            jsonEncode({
              'results': [
                {
                  'local_id': 'sk1',
                  'ok': false,
                  'warnings': [],
                  'error': {'type': 'invalid_step_payload', 'message': 'bad plan ' * 200},
                },
              ],
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      }),
    );
    final storage = _FakeStorageService();
    const root = DesktopProjectRoot('/tmp/project');

    var turnCount = 0;
    final provider = _FakeAiProvider((_, __) async {
      turnCount++;
      return AiTurnResult(assistantText: turnCount == 1 ? _manifestText : _onePartPlanText);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: AiModellingScreen(provider: provider, documentApi: client, storageService: storage, projectRoot: root),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
    await tester.pumpAndSettle();

    tester.view.physicalSize = const Size(800, 480);
    tester.view.devicePixelRatio = 1;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const Key('aiModellingOrchestrationDismiss')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Validation failed for "Mounting Plate"'), findsNothing);
  });

  testWidgets('Retry after a validation failure re-asks the LLM and reuses the same Part, not a new one',
      (tester) async {
    var createPartCalls = 0;
    var validateCalls = 0;
    Future<http.Response> handler(http.Request request) async {
      {
        final path = request.url.path;
        if (path == '/document/parts' && request.method == 'POST') {
          createPartCalls++;
          return http.Response(jsonEncode({'id': 'part-1', 'name': 'part', 'feature_ids': []}), 201);
        }
        if (path.endsWith('/ai-plan/validate')) {
          validateCalls++;
          final body = request.body.isEmpty ? <String, dynamic>{} : jsonDecode(request.body) as Map<String, dynamic>;
          final steps = ((body['steps'] as List?) ?? []).cast<Map<String, dynamic>>();
          // The first two validate calls fail (the first attempt and its one
          // automatic retry); every later call (the manual Retry) succeeds.
          final ok = validateCalls > 2;
          return http.Response(
            jsonEncode({
              'results': [
                for (final step in steps)
                  {
                    'local_id': step['local_id'],
                    'ok': ok,
                    'warnings': [],
                    'error': ok ? null : {'type': 'invalid_step_payload', 'message': 'bad plan'},
                  },
              ],
            }),
            200,
          );
        }
        if (RegExp(r'^/document/parts/part-\d+/features/sketch$').hasMatch(path)) {
          return http.Response(jsonEncode({'type': 'sketch', 'id': 'feat-sk-1', 'locked': false, 'sketch_id': 'sketch-1'}), 201);
        }
        if (RegExp(r'^/sketch/sketches/sketch-\d+/points$').hasMatch(path)) {
          return http.Response(jsonEncode({'id': 'point-1', 'x': 0.0, 'y': 0.0}), 201);
        }
        if (RegExp(r'^/sketch/sketches/sketch-\d+/rectangles$').hasMatch(path)) {
          return http.Response(
            jsonEncode({
              'id': 'rect-1',
              'corner_point_ids': ['point-1', 'point-1', 'point-1', 'point-1'],
              'line_ids': ['line-1', 'line-2', 'line-3', 'line-4'],
              'axis_aligned': true,
            }),
            201,
          );
        }
        if (RegExp(r'^/document/parts/part-\d+/extrude-features$').hasMatch(path)) {
          return http.Response(
            jsonEncode({
              'type': 'extrude',
              'id': 'feat-extrude-1',
              'locked': false,
              'sketch_feature_id': 'feat-sk-1',
              'extrude_type': 'boss',
              'start_distance': 0.0,
              'end_distance': 10.0,
              'target_body_ids': [],
            }),
            201,
          );
        }
        if (path == '/document/parts/part-1/occurrences') {
          return http.Response(jsonEncode([]), 200);
        }
        return http.Response('not found', 404);
      }
    }

    final client = DocumentApiClient(httpClient: MockClient(handler));
    final sketchClient = SketchApiClient(httpClient: MockClient(handler));
    final storage = _FakeStorageService();
    const root = DesktopProjectRoot('/tmp/project');

    const onePartManifestText = '''
I found one distinct part.
```json
{"kind": "part_manifest", "parts": [
  {"name": "Mounting Plate", "type_prefix": "PLATE", "summary": "60x40x10mm plate"}
]}
```''';

    var turnCount = 0;
    final provider = _FakeAiProvider((transcript, __) async {
      turnCount++;
      // Turn 1: manifest. Turn 2: the initial (failing) plan. Turn 3: the
      // automatic retry's revised-plan request - the failure, with its real
      // error text, must already be in the transcript as its own turn by
      // this point (D-1's whole point). Turn 4: the manual Retry, same shape.
      if (turnCount >= 3) {
        expect(
          transcript.map((m) => m.text),
          anyElement(allOf(contains('For "Mounting Plate": The plan failed validation'), contains('bad plan'))),
          reason: "the failure must be fed back to the LLM before it's asked to retry",
        );
        expect(transcript.last.text, contains('Please propose a revised plan for "Mounting Plate"'));
        expect(transcript.last.role, AiMessageRole.user);
      }
      return AiTurnResult(assistantText: turnCount == 1 ? onePartManifestText : _onePartPlanText);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: AiModellingScreen(
          provider: provider,
          documentApi: client,
          sketchApi: sketchClient,
          storageService: storage,
          projectRoot: root,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A single plate');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('aiModellingManifestAskEach')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
    await tester.pumpAndSettle();

    expect(find.textContaining('Validation failed for "Mounting Plate"'), findsOneWidget);
    expect(createPartCalls, 1);
    expect(validateCalls, 2, reason: 'one automatic retry after the first validation failure, then a stop');
    expect(turnCount, 3);

    await tester.tap(find.byKey(const Key('aiModellingOrchestrationRetry')));
    await tester.pumpAndSettle();
    // The retry succeeded this time - straight through to the save dialog (asked for below), still for the *same* real Part
    // The retry succeeded this time - straight through to the save dialog,
    // still for the *same* real Part ("part-1") `createPartCalls` proves was
    // only ever created once.
    expect(find.text('Save "Mounting Plate" as…'), findsOneWidget);
    expect(createPartCalls, 1);
    expect(validateCalls, 3);
  });

  testWidgets('Retry after a cancelled save re-opens the save dialog directly, without another LLM turn',
      (tester) async {
    var createPartCalls = 0;
    Future<http.Response> handler(http.Request request) async {
      final path = request.url.path;
      if (path == '/document/parts' && request.method == 'POST') {
        createPartCalls++;
        return http.Response(jsonEncode({'id': 'part-1', 'name': 'part', 'feature_ids': []}), 201);
      }
      if (path.endsWith('/ai-plan/validate')) {
        final body = request.body.isEmpty ? <String, dynamic>{} : jsonDecode(request.body) as Map<String, dynamic>;
        final steps = ((body['steps'] as List?) ?? []).cast<Map<String, dynamic>>();
        return http.Response(
          jsonEncode({
            'results': [
              for (final step in steps) {'local_id': step['local_id'], 'ok': true, 'warnings': [], 'error': null},
            ],
          }),
          200,
        );
      }
      if (RegExp(r'^/document/parts/part-\d+/features/sketch$').hasMatch(path)) {
        return http.Response(jsonEncode({'type': 'sketch', 'id': 'feat-sk-1', 'locked': false, 'sketch_id': 'sketch-1'}), 201);
      }
      if (RegExp(r'^/sketch/sketches/sketch-\d+/points$').hasMatch(path)) {
        return http.Response(jsonEncode({'id': 'point-1', 'x': 0.0, 'y': 0.0}), 201);
      }
      if (RegExp(r'^/sketch/sketches/sketch-\d+/rectangles$').hasMatch(path)) {
        return http.Response(
          jsonEncode({
            'id': 'rect-1',
            'corner_point_ids': ['point-1', 'point-1', 'point-1', 'point-1'],
            'line_ids': ['line-1', 'line-2', 'line-3', 'line-4'],
            'axis_aligned': true,
          }),
          201,
        );
      }
      if (RegExp(r'^/document/parts/part-\d+/extrude-features$').hasMatch(path)) {
        return http.Response(
          jsonEncode({
            'type': 'extrude',
            'id': 'feat-extrude-1',
            'locked': false,
            'sketch_feature_id': 'feat-sk-1',
            'extrude_type': 'boss',
            'start_distance': 0.0,
            'end_distance': 10.0,
            'target_body_ids': [],
          }),
          201,
        );
      }
      if (path == '/document/parts/part-1/occurrences') {
        return http.Response(jsonEncode([]), 200);
      }
      if (path == '/document/export/native') {
        return http.Response(
          jsonEncode({
            'schema_version': 2,
            'document': {
              'id': 'doc-part-1',
              'root_part_id': 'part-1',
              'parts': [
                {'id': 'part-1', 'occurrences': []},
              ],
            },
            'sketches': [],
          }),
          200,
        );
      }
      return http.Response('not found', 404);
    }

    final client = DocumentApiClient(httpClient: MockClient(handler));
    final sketchClient = SketchApiClient(httpClient: MockClient(handler));
    final storage = _FakeStorageService();
    const root = DesktopProjectRoot('/tmp/project');

    const onePartManifestText = '''
I found one distinct part.
```json
{"kind": "part_manifest", "parts": [
  {"name": "Mounting Plate", "type_prefix": "PLATE", "summary": "60x40x10mm plate"}
]}
```''';

    var turnCount = 0;
    final provider = _FakeAiProvider((_, __) async {
      turnCount++;
      return AiTurnResult(assistantText: turnCount == 1 ? onePartManifestText : _onePartPlanText);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: AiModellingScreen(
          provider: provider,
          documentApi: client,
          sketchApi: sketchClient,
          storageService: storage,
          projectRoot: root,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A single plate');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();

    // The dialogs only open when asked for (W3): tick "Ask before saving each file".
    await tester.tap(find.byKey(const Key('aiModellingManifestAskEach')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
    await tester.pumpAndSettle();

    // The part itself built successfully - only the save prompt is
    // dismissed.
    expect(find.text('Save "Mounting Plate" as…'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Save cancelled for "Mounting Plate"'), findsOneWidget);
    expect(find.byKey(const Key('aiModellingOrchestrationRetry')), findsOneWidget);
    expect(createPartCalls, 1);
    final turnCountAtCancel = turnCount;

    await tester.tap(find.byKey(const Key('aiModellingOrchestrationRetry')));
    await tester.pumpAndSettle();

    // Straight back to the save dialog - no new LLM turn, no new Part.
    expect(find.text('Save "Mounting Plate" as…'), findsOneWidget);
    expect(turnCount, turnCountAtCancel);
    expect(createPartCalls, 1);

    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(storage.writtenFiles.keys, contains('PLATE_001.didsa'));
  });


  // Gap-closure (`13-...md`'s own E-1): a real end-to-end widget test
  // driving `_runAssemblyCycle`'s new `AssemblyDocumentClient.openAssembly`
  // branch through this sandbox's `testWidgets` pump loop was attempted and
  // dropped - the same real `dart:io`/`FileCache` (`path_provider`'s
  // platform channel, unavailable in a widget test) that
  // `part_screen_test.dart`'s own "Assembly support Phase 16" group already
  // found "reliably too slow/flaky" for `openAssembly` specifically (see
  // that group's own comment) hangs here too, for the identical reason.
  // Following that file's own precedent: the manifest-confirm panel's new
  // UI is covered directly below (no `openAssembly` call involved at all -
  // selecting an option is pure widget state), and the new request-text
  // wording `_runAssemblyCycle` sends once it *has* opened an existing
  // assembly is covered as a pure unit test in `ai_scoping_prompt_test.dart`
  // (`assemblyModeAssemblyIntoExistingRequestText`) - together these cover
  // everything genuinely new here except the `openAssembly` call itself,
  // which is exactly the part already covered, composer-level, by
  // `assembly_document_client_test.dart`.
  testWidgets(
    'Gap-closure E-1: the manifest-confirm panel offers inserting into an existing assembly file, '
    'defaulting to "create a new assembly"',
    (tester) async {
      final client = DocumentApiClient(
        httpClient: MockClient((request) async {
          if (request.url.path == '/document/parts' && request.method == 'POST') {
            return http.Response(jsonEncode({'id': 'part-1', 'name': 'part', 'feature_ids': []}), 201);
          }
          return http.Response('not found', 404);
        }),
      );
      final storage = _FakeStorageService();
      const root = DesktopProjectRoot('/tmp/project');
      // A pre-existing native file under the project root - discovered by
      // `_loadExistingAssemblyFileOptions` (fired once a manifest is
      // detected) via the ordinary `StorageService.listFiles` this app
      // already uses everywhere else for this, no real file I/O beyond
      // that.
      storage.writtenFiles['EXISTING_ASM.DIDSAprt'] = Uint8List.fromList(utf8.encode('{}'));

      var turnCount = 0;
      final provider = _FakeAiProvider((_, __) async {
        turnCount++;
        return AiTurnResult(assistantText: turnCount == 1 ? _manifestText : _onePartPlanText);
      });

      await tester.pumpWidget(
        MaterialApp(
          home: AiModellingScreen(provider: provider, documentApi: client, storageService: storage, projectRoot: root),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Assembly'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
      await tester.tap(find.byKey(const Key('aiModellingSend')));
      await tester.pumpAndSettle();

      // Defaults to "create a new assembly" - the pre-E-1 behavior - not
      // the existing file, even though one is available.
      final dropdownFinder = find.byKey(const Key('aiModellingManifestAssemblyTarget'));
      expect(dropdownFinder, findsOneWidget);
      expect(find.text('Create a new assembly file'), findsOneWidget);

      await tester.tap(dropdownFinder);
      await tester.pumpAndSettle();
      expect(find.text('Insert into "EXISTING_ASM.DIDSAprt"'), findsWidgets);
      await tester.tap(find.text('Insert into "EXISTING_ASM.DIDSAprt"').last);
      await tester.pumpAndSettle();

      // The selection stuck - the dropdown's own closed-state label now
      // shows it (asserted by key, `_assemblyTargetRelativePath` is a
      // private field with no test-visible getter, matching this
      // codebase's own "assert on what the user sees" convention for
      // other panel state, e.g. the mode toggle's own tests).
      expect(
        find.descendant(of: dropdownFinder, matching: find.text('Insert into "EXISTING_ASM.DIDSAprt"')),
        findsOneWidget,
      );

      // "Back to chat" clears the selection, same as every other
      // manifest-confirm field.
      await tester.tap(find.byKey(const Key('aiModellingManifestCancel')));
      await tester.pumpAndSettle();
      expect(dropdownFinder, findsNothing);
    },
  );

  testWidgets('Gap-closure E-1: no existing native files means no assembly-target dropdown at all', (tester) async {
    final client = DocumentApiClient(
      httpClient: MockClient((request) async {
        if (request.url.path == '/document/parts' && request.method == 'POST') {
          return http.Response(jsonEncode({'id': 'part-1', 'name': 'part', 'feature_ids': []}), 201);
        }
        return http.Response('not found', 404);
      }),
    );
    final storage = _FakeStorageService();
    const root = DesktopProjectRoot('/tmp/project');

    var turnCount = 0;
    final provider = _FakeAiProvider((_, __) async {
      turnCount++;
      return AiTurnResult(assistantText: turnCount == 1 ? _manifestText : _onePartPlanText);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: AiModellingScreen(provider: provider, documentApi: client, storageService: storage, projectRoot: root),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('aiModellingManifestAssemblyTarget')), findsNothing);
  });

  // Bug report 2026-12-18: on a phone the assembly-target dropdown overflowed (it sized itself to its widest item, a long
  // 'Insert into "…"' path). A RenderFlex overflow is reported as a test failure, so pumping the panel narrow is the check.
  testWidgets('the assembly-target dropdown fits a phone-width panel with a long file name', (tester) async {
    tester.view.physicalSize = const Size(360, 1600); // tall: only the width is under test
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = DocumentApiClient(
      httpClient: MockClient((request) async {
        if (request.url.path == '/document/parts' && request.method == 'POST') {
          return http.Response(jsonEncode({'id': 'part-1', 'name': 'part', 'feature_ids': []}), 201);
        }
        return http.Response('not found', 404);
      }),
    );
    final storage = _FakeStorageService();
    const root = DesktopProjectRoot('/tmp/project');
    const longName = 'subassemblies/A_VERY_LONG_TOP_LEVEL_ASSEMBLY_FILE_NAME_FOR_THE_TEST.didsa';
    storage.writtenFiles[longName] = Uint8List.fromList(utf8.encode('{}'));

    var turnCount = 0;
    final provider = _FakeAiProvider((_, __) async {
      turnCount++;
      return AiTurnResult(assistantText: turnCount == 1 ? _manifestText : _onePartPlanText);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: AiModellingScreen(provider: provider, documentApi: client, storageService: storage, projectRoot: root),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();

    final dropdownFinder = find.byKey(const Key('aiModellingManifestAssemblyTarget'));
    expect(dropdownFinder, findsOneWidget);
    await tester.tap(dropdownFinder);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Insert into "$longName"').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getSize(dropdownFinder).width, lessThanOrEqualTo(360));
  });
}

const _matesPlanText = '''
Here are the mates.
```json
{"version": 1, "steps": [
  {"local_id": "m1", "kind": "mate", "type": "coincident", "references": [
    {"occurrence_id": "existing:occ-plate", "face_selector": {"direction": "+z"}},
    {"occurrence_id": "existing:occ-tube", "face_selector": {"direction": "-z"}}
  ]}
]}
```''';

void mateTurnTests() {
  testWidgets('after the place plan, a mate turn lists the placed components and builds the mates before saving',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final base = _fullOrchestrationHandler();
    final requests = <String>[];
    Future<http.Response> handler(http.Request request) async {
      final path = request.url.path;
      requests.add('${request.method} $path');
      if (path == '/document/parts/part-3/occurrences' && request.method == 'GET') {
        Map<String, dynamic> occ(String id, String ref, String part) => {
              'id': id,
              'external_ref': ref,
              'resolved_part_id': part,
              'transform': {'translation': [0, 0, 0], 'rotation_axis': [0, 0, 1], 'rotation_angle_degrees': 0},
            };
        return http.Response(
          jsonEncode([occ('occ-plate', 'PLATE_001.didsa', 'part-1'), occ('occ-tube', 'TUBE_001.didsa', 'part-2')]),
          200,
        );
      }
      if (path == '/document/parts/part-3/mates' && request.method == 'POST') {
        return http.Response(
          jsonEncode({'id': 'mate-1', 'type': 'coincident', 'references': [], 'value': null, 'flipped': false}),
          201,
        );
      }
      if (path.startsWith('/document/parts/part-3/occurrences/') && path.endsWith('/solve')) {
        return http.Response(
          jsonEncode({
            'id': 'occ-tube',
            'transform': {'translation': [0, 0, 0], 'rotation_axis': [0, 0, 1], 'rotation_angle_degrees': 0},
          }),
          200,
        );
      }
      return base(request);
    }

    final client = DocumentApiClient(httpClient: MockClient(handler));
    final sketchClient = SketchApiClient(httpClient: MockClient(handler));
    final storage = _FakeStorageService();
    final sent = <List<AiChatMessage>>[];
    final provider = _FakeAiProvider((transcript, _) async {
      sent.add(List.of(transcript));
      return AiTurnResult(
        assistantText: switch (sent.length) {
          1 => _manifestText,
          2 || 3 => _onePartPlanText,
          4 => _assemblyPlanText,
          _ => _matesPlanText,
        },
      );
    });
    await tester.pumpWidget(MaterialApp(
      home: AiModellingScreen(
        provider: provider,
        documentApi: client,
        sketchApi: sketchClient,
        storageService: storage,
        projectRoot: const DesktopProjectRoot('/tmp/project'),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
    await tester.pumpAndSettle();

    // The mate turn ran before the assembly's save dialog: it listed both placed components by their real ids.
    expect(sent, hasLength(5));
    final mateRequest = sent.last.last.text;
    expect(mateRequest, contains('Placed Components:'));
    expect(mateRequest, contains('existing:occ-plate'));
    expect(mateRequest, contains('existing:occ-tube'));
    expect(requests, contains('POST /document/parts/part-3/mates'));
    // W3: saved straight to the name confirmed on the plan panel - no dialog.
    expect(find.textContaining(' as…'), findsNothing);
    expect(find.text('1 mate added.'), findsOneWidget);
  });

  testWidgets('stated assumptions show on the confirm panel; a correction goes back as a chat turn for a new manifest',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final sent = <List<AiChatMessage>>[];
    final provider = _FakeAiProvider((transcript, _) async {
      sent.add(List.of(transcript));
      return AiTurnResult(
        assistantText: sent.length == 1
            ? '```json\n{"kind": "part_manifest", "parts": [{"name": "Block", "type_prefix": "BLOCK", "summary": "a block"}], '
                '"assumptions": ["Block height read as 30 (unclear)"]}\n```'
            : _manifestText,
      );
    });
    final client = DocumentApiClient(httpClient: MockClient(_fullOrchestrationHandler()));
    await tester.pumpWidget(MaterialApp(
      home: AiModellingScreen(
        provider: provider,
        documentApi: client,
        sketchApi: SketchApiClient(httpClient: MockClient(_fullOrchestrationHandler())),
        storageService: _FakeStorageService(),
        projectRoot: const DesktopProjectRoot('/tmp/project'),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A block');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('aiModellingManifestAssumptions')), findsOneWidget);
    expect(find.text('- Block height read as 30 (unclear)'), findsOneWidget);
    expect(find.byKey(const Key('aiModellingManifestConfirm')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('aiModellingManifestCorrections')), 'The height is 40.');
    await tester.pump();
    expect(find.byKey(const Key('aiModellingManifestConfirm')), findsNothing);
    await tester.tap(find.byKey(const Key('aiModellingManifestSendCorrections')));
    await tester.pumpAndSettle();

    expect(sent, hasLength(2));
    expect(sent.last.last.text, assemblyModeCorrectionsText('The height is 40.'));
    // The revised manifest is back on the confirm panel, with nothing built yet.
    expect(find.text('Found 2 part(s)'), findsOneWidget);
    expect(find.byKey(const Key('aiModellingManifestAssumptions')), findsNothing);
  });
}

Uint8List _importZip({required List<Map<String, dynamic>> mates, List<Map<String, String>> intended = const []}) {
  Map<String, Object> plan(String id) => {
        'version': 1,
        'steps': [
          {'local_id': id, 'kind': 'sketch', 'plane': 'XY'},
        ],
      };
  final files = <String, Object>{
    '00_manifest.json': {
      'kind': 'part_manifest',
      'parts': [
        {'name': 'Mounting Plate', 'type_prefix': 'PLATE', 'summary': 'a plate'},
        {'name': 'Support Tube', 'type_prefix': 'TUBE', 'summary': 'a tube'},
      ],
    },
    '01_PLATE.json': plan('s1'),
    '02_TUBE.json': plan('s2'),
    '99_assembly.json': {
      'version': 1,
      'steps': [
        {'local_id': 'plate', 'kind': 'add_component', 'relative_path': 'PLATE_001.didsa'},
        {'local_id': 'tube', 'kind': 'add_component', 'relative_path': 'TUBE_001.didsa'},
        ...mates,
      ],
      if (intended.isNotEmpty) 'intended_motion': intended,
    },
  };
  final archive = Archive();
  for (final entry in files.entries) {
    final bytes = utf8.encode(jsonEncode(entry.value));
    archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// The occurrences the placement run has put into the assembly so far, read back from the `import/native` bodies (the
/// fake backend's export never carries the earlier ones, so each body holds only its own component).
List<Map<String, dynamic>> _occurrencesImported(List<String> bodies) {
  final seen = <String>{};
  return [
    for (final body in bodies)
      for (final o in _occurrencesInImport(body))
        if (seen.add(o['id'] as String)) o,
  ];
}

List<Map<String, dynamic>> _occurrencesInImport(String body) {
  final document = (jsonDecode(body) as Map<String, dynamic>)['document'] as Map<String, dynamic>;
  final root = (document['parts'] as List).cast<Map<String, dynamic>>().firstWhere((p) => p['id'] == document['root_part_id']);
  return [
    for (final o in (root['occurrences'] as List).cast<Map<String, dynamic>>())
      {
        'id': o['id'],
        'external_ref': o['external_ref'],
        'resolved_part_id': o['resolved_part_id'],
        'transform': o['transform'] ?? {'translation': [0, 0, 0], 'rotation_axis': [0, 0, 1], 'rotation_angle_degrees': 0},
      },
  ];
}

const _importedMate = {
  'local_id': 'm1',
  'kind': 'mate',
  'type': 'coincident',
  'references': [
    {'occurrence_id': 'plate', 'face_selector': {'direction': '+z'}},
    {'occurrence_id': 'tube', 'face_selector': {'direction': '-z'}},
  ],
};

/// Runs the import-zip flow up to the assembly's save dialog (a fake provider that fails the test if it is ever
/// asked anything) and returns what the fake backend saw.
Future<({List<Map<String, dynamic>> validateBodies, List<String> requests, List<String> imports})> _runImportedZip(
  WidgetTester tester,
  Uint8List zip, {
  bool failMateValidation = false,
  bool rejectMates422 = false,
  int failMateValidations = 0,
  Map<String, dynamic> Function(List<String> occurrenceIds)? statusFor,
  Future<String?> Function()? pickMatesText,
  Future<AiTurnResult> Function(List<AiChatMessage> transcript, String? systemPrompt)? providerHandler,
}) async {
  var mateValidationsFailed = 0;
  SharedPreferences.setMockInitialValues({});
  final base = _fullOrchestrationHandler();
  final requests = <String>[];
  final validateBodies = <Map<String, dynamic>>[];
  final imports = <String>[];
  Future<http.Response> handler(http.Request request) async {
    final path = request.url.path;
    requests.add('${request.method} $path');
    if (path.endsWith('/ai-plan/validate') && path.contains('part-3')) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      validateBodies.add(body);
      final steps = (body['steps'] as List).cast<Map<String, dynamic>>();
      final isMates = steps.any((step) => step['kind'] == 'mate');
      if (isMates && rejectMates422) {
        return http.Response(
          jsonEncode({
            'detail': [
              {'type': 'enum', 'loc': ['body', 'steps', 0, 'mate', 'references', 0, 'face_selector', 'direction'], 'msg': "Input should be '+x', '-x', '+y', '-y', '+z' or '-z'"},
            ],
          }),
          422,
        );
      }
      if (isMates && (failMateValidation || mateValidationsFailed++ < failMateValidations)) {
        return http.Response(
          jsonEncode({
            'results': [
              for (final step in steps)
                {
                  'local_id': step['local_id'],
                  'ok': false,
                  'warnings': [],
                  'error': {'type': 'invalid_step_payload', 'message': 'no such face'},
                },
            ],
          }),
          200,
        );
      }
    }
    if (path == '/document/import/native') imports.add(request.body);
    if (path == '/document/parts/part-3/occurrences' && request.method == 'GET' && imports.isNotEmpty) {
      return http.Response(jsonEncode(_occurrencesImported(imports)), 200);
    }
    if (path == '/document/parts/part-3/constraint-status' && request.method == 'GET' && statusFor != null) {
      final ids = [for (final o in _occurrencesImported(imports)) o['id'] as String];
      return http.Response(jsonEncode(statusFor(ids)), 200);
    }
    if (path == '/document/parts/part-3/mates' && request.method == 'POST') {
      return http.Response(
        jsonEncode({'id': 'mate-1', 'type': 'coincident', 'references': [], 'value': null, 'flipped': false}),
        201,
      );
    }
    if (path.startsWith('/document/parts/part-3/occurrences/') && path.endsWith('/solve')) {
      return http.Response(
        jsonEncode({
          'id': 'occ',
          'transform': {'translation': [0, 0, 0], 'rotation_axis': [0, 0, 1], 'rotation_angle_degrees': 0},
        }),
        200,
      );
    }
    return base(request);
  }

  final provider = _FakeAiProvider(
    providerHandler ?? (_, __) async => fail('an imported zip must not ask the in-app provider anything'),
  );
  await tester.pumpWidget(MaterialApp(
    home: AiModellingScreen(
      provider: provider,
      documentApi: DocumentApiClient(httpClient: MockClient(handler)),
      sketchApi: SketchApiClient(httpClient: MockClient(handler)),
      storageService: _FakeStorageService(),
      projectRoot: const DesktopProjectRoot('/tmp/project'),
      pickImportZip: () async => zip,
      pickMatesText: pickMatesText,
    ),
  ));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Assembly'));
  await tester.pumpAndSettle();
  await tester.tap(find.byTooltip('Import plan from file (.json or .zip)'));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
  await tester.pumpAndSettle();
  return (validateBodies: validateBodies, requests: requests, imports: imports);
}

void importedMatesTests() {
  testWidgets('an imported zip with mates: placements first, then the mates with real occurrence ids, before the save',
      (tester) async {
    final run = await _runImportedZip(tester, _importZip(mates: [_importedMate]));

    // The assembly's two validations: placements alone, then the mates alone.
    expect(run.validateBodies, hasLength(2));
    final placementKinds = [for (final s in run.validateBodies[0]['steps'] as List) s['kind']];
    expect(placementKinds, ['add_component', 'add_component']);
    final mateStep = (run.validateBodies[1]['steps'] as List).single as Map<String, dynamic>;
    expect(mateStep['kind'], 'mate');
    final refIds = [for (final r in mateStep['references'] as List) (r as Map)['occurrence_id'] as String];
    // The plan's own local ids ("plate", "tube") are gone, replaced by the ids the placement run really created.
    expect(refIds, everyElement(startsWith('existing:')));
    expect(refIds[0], isNot(refIds[1]));
    for (final id in refIds) {
      final occurrenceId = id.substring('existing:'.length);
      expect(run.imports.any((body) => body.contains(occurrenceId)), isTrue, reason: '$id was never created');
    }
    // Both placements were built (two imports) before the mate was created, and the save dialog comes after.
    expect(run.imports, hasLength(2));
    expect(run.requests, contains('POST /document/parts/part-3/mates'));
    expect(run.requests.lastIndexOf('POST /document/import/native'),
        lessThan(run.requests.indexOf('POST /document/parts/part-3/mates')));
    // W3: saved straight to the name confirmed on the plan panel - no dialog.
    expect(find.textContaining(' as…'), findsNothing);
    expect(find.text('1 mate added.'), findsOneWidget);
  });

  testWidgets('an imported zip whose mates fail validation still saves the placed assembly, with the reason', (tester) async {
    final run = await _runImportedZip(tester, _importZip(mates: [_importedMate]), failMateValidation: true);

    expect(run.requests, isNot(contains('POST /document/parts/part-3/mates')));
    // W3: saved straight to the name confirmed on the plan panel - no dialog.
    expect(find.textContaining(' as…'), findsNothing);
    expect(find.textContaining('Saved without mates: the mates plan failed validation.'), findsOneWidget);
    expect(find.textContaining('no such face'), findsOneWidget);
    expect(find.byKey(const Key('aiModellingOpenAssembly')), findsOneWidget);
  });

  testWidgets('an imported zip whose mates plan the server rejects outright (HTTP 422) still saves the placed assembly',
      (tester) async {
    final run = await _runImportedZip(tester, _importZip(mates: [_importedMate]), rejectMates422: true);

    expect(run.requests, isNot(contains('POST /document/parts/part-3/mates')));
    // W3: saved straight to the name confirmed on the plan panel - no dialog.
    expect(find.textContaining(' as…'), findsNothing);
    expect(find.textContaining('Saved without mates: the mates plan was rejected.'), findsOneWidget);
    expect(find.textContaining('Input should be'), findsOneWidget);
    expect(find.byKey(const Key('aiModellingOpenAssembly')), findsOneWidget);
    expect(find.byKey(const Key('aiModellingOrchestrationRetry')), findsNothing); // not stopped
  });

  testWidgets('an imported zip with no mates says so and saves the placed assembly', (tester) async {
    final run = await _runImportedZip(tester, _importZip(mates: const []));

    expect(run.validateBodies, hasLength(1));
    expect(find.textContaining('the imported assembly plan has none'), findsOneWidget);
  });
}

Map<String, dynamic> _freeStatus() => {
      'occ-plate': {'status': 'fixed', 'dof': 0, 'free_motions': []},
      'occ-tube': {
        'status': 'under_constrained',
        'dof': 3,
        'free_motions': [
          {'kind': 'slide', 'direction': [1.0, 0.0, 0.0]},
          {'kind': 'slide', 'direction': [0.0, 1.0, 0.0]},
          {'kind': 'spin', 'axis': [0.0, 0.0, 1.0], 'through': [0.0, 0.0, 0.0]},
        ],
      },
    };

Map<String, dynamic> _heldStatus() => {
      'occ-plate': {'status': 'fixed', 'dof': 0, 'free_motions': []},
      'occ-tube': {'status': 'fully_constrained', 'dof': 0, 'free_motions': []},
    };

const _followUpMatesText = '''
```json
{"version": 1, "steps": [
  {"local_id": "m2", "kind": "mate", "type": "coincident", "references": [
    {"occurrence_id": "existing:occ-plate", "face_selector": {"direction": "+x"}},
    {"occurrence_id": "existing:occ-tube", "face_selector": {"direction": "-x"}}
  ]}
]}
```''';

const _intendedMatesText = '''
```json
{"version": 1, "steps": [
  {"local_id": "m1", "kind": "mate", "type": "coincident", "references": [
    {"occurrence_id": "existing:occ-plate", "face_selector": {"direction": "+z"}},
    {"occurrence_id": "existing:occ-tube", "face_selector": {"direction": "-z"}}
  ]}
], "intended_motion": [{"component": "existing:occ-tube", "motion": "spins about its axle"}]}
```''';

/// An in-app Assembly run up to its save dialog: the provider replies in order (manifest, two parts, the assembly,
/// then [laterReplies]: the mates turn, and a follow-up if one is sent); the constraint status is [status] by call
/// number (0 = the first check). Returns what the provider was sent and how many mates were created.
Future<({List<List<AiChatMessage>> sent, int matesCreated, int statusCalls})> _runInAppAssemblyWithCheck(
  WidgetTester tester, {
  required List<String> laterReplies,
  required Map<String, dynamic> Function(int call) status,
}) async {
  SharedPreferences.setMockInitialValues({});
  final base = _fullOrchestrationHandler();
  var matesCreated = 0;
  var statusCalls = 0;
  Future<http.Response> handler(http.Request request) async {
    final path = request.url.path;
    if (path == '/document/parts/part-3/occurrences' && request.method == 'GET') {
      Map<String, dynamic> occ(String id, String ref, String part) => {
            'id': id,
            'external_ref': ref,
            'resolved_part_id': part,
            'transform': {'translation': [0, 0, 0], 'rotation_axis': [0, 0, 1], 'rotation_angle_degrees': 0},
          };
      return http.Response(
        jsonEncode([occ('occ-plate', 'PLATE_001.didsa', 'part-1'), occ('occ-tube', 'TUBE_001.didsa', 'part-2')]),
        200,
      );
    }
    if (path == '/document/parts/part-3/constraint-status' && request.method == 'GET') {
      return http.Response(jsonEncode(status(statusCalls++)), 200);
    }
    if (path == '/document/parts/part-3/mates' && request.method == 'POST') {
      matesCreated++;
      return http.Response(
        jsonEncode({'id': 'mate-$matesCreated', 'type': 'coincident', 'references': [], 'value': null, 'flipped': false}),
        201,
      );
    }
    if (path.startsWith('/document/parts/part-3/occurrences/') && path.endsWith('/solve')) {
      return http.Response(
        jsonEncode({
          'id': 'occ-tube',
          'transform': {'translation': [0, 0, 0], 'rotation_axis': [0, 0, 1], 'rotation_angle_degrees': 0},
        }),
        200,
      );
    }
    return base(request);
  }

  final sent = <List<AiChatMessage>>[];
  final provider = _FakeAiProvider((transcript, _) async {
    sent.add(List.of(transcript));
    final n = sent.length;
    if (n == 1) return AiTurnResult(assistantText: _manifestText);
    if (n <= 3) return AiTurnResult(assistantText: _onePartPlanText);
    if (n == 4) return AiTurnResult(assistantText: _assemblyPlanText);
    return AiTurnResult(assistantText: laterReplies[n - 5]);
  });
  await tester.pumpWidget(MaterialApp(
    home: AiModellingScreen(
      provider: provider,
      documentApi: DocumentApiClient(httpClient: MockClient(handler)),
      sketchApi: SketchApiClient(httpClient: MockClient(handler)),
      storageService: _FakeStorageService(),
      projectRoot: const DesktopProjectRoot('/tmp/project'),
    ),
  ));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Assembly'));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
  await tester.tap(find.byKey(const Key('aiModellingSend')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
  await tester.pumpAndSettle();
  return (sent: sent, matesCreated: matesCreated, statusCalls: statusCalls);
}

void completenessTests() {
  testWidgets('a component left free gets one follow-up mates turn naming its free motions, then the check runs again',
      (tester) async {
    final run = await _runInAppAssemblyWithCheck(
      tester,
      laterReplies: [_matesPlanText, _followUpMatesText],
      status: (call) => call == 0 ? _freeStatus() : _heldStatus(),
    );

    expect(run.sent, hasLength(6));
    final followUp = run.sent.last.last.text;
    expect(followUp, contains('can still move'));
    expect(followUp, contains('existing:occ-tube'));
    expect(followUp, contains('slide along x, slide along y, spin about z'));
    expect(followUp, contains('intended_motion'));
    expect(followUp, isNot(contains('existing:occ-plate'))); // the fixed one is not listed
    expect(run.matesCreated, 2);
    expect(run.statusCalls, 2);
    expect(find.byKey(const Key('aiModellingCompletenessReport')), findsOneWidget);
    expect(find.textContaining('TUBE_001.didsa: fully constrained'), findsOneWidget);
    expect(find.textContaining('The follow-up added 1 mate added.'), findsOneWidget);
  });

  testWidgets('a component declared meant to move is reported with its intent and gets no follow-up', (tester) async {
    final run = await _runInAppAssemblyWithCheck(
      tester,
      laterReplies: [_intendedMatesText],
      status: (_) => _freeStatus(),
    );

    expect(run.sent, hasLength(5)); // manifest, two parts, assembly, mates: nothing more
    expect(run.statusCalls, 1);
    expect(find.textContaining('meant to move: "spins about its axle"'), findsOneWidget);
  });

  testWidgets('the follow-up is sent at most once, even when the component is still free afterwards', (tester) async {
    final run = await _runInAppAssemblyWithCheck(
      tester,
      laterReplies: [_matesPlanText, _followUpMatesText, _followUpMatesText],
      status: (_) => _freeStatus(),
    );

    expect(run.sent, hasLength(6)); // never a seventh turn
    expect(run.statusCalls, 2);
    expect(find.textContaining('TUBE_001.didsa: free to move: slide along x'), findsOneWidget);
  });

  testWidgets('a follow-up that only declares the free motion intended adds no mates and shows the intent',
      (tester) async {
    final run = await _runInAppAssemblyWithCheck(
      tester,
      laterReplies: [
        _matesPlanText,
        '{"version": 1, "steps": [], "intended_motion": [{"component": "existing:occ-tube", "motion": "swivels"}]}',
      ],
      status: (_) => _freeStatus(),
    );

    expect(run.sent, hasLength(6));
    expect(run.matesCreated, 1);
    expect(find.textContaining('meant to move: "swivels"'), findsOneWidget);
    expect(find.textContaining('declared the free motion intended'), findsOneWidget);
  });

  testWidgets('fully held components need no follow-up and the report says so', (tester) async {
    final run = await _runInAppAssemblyWithCheck(tester, laterReplies: [_matesPlanText], status: (_) => _heldStatus());

    expect(run.sent, hasLength(5));
    expect(find.textContaining('TUBE_001.didsa: fully constrained'), findsOneWidget);
    expect(find.textContaining('PLATE_001.didsa: fixed'), findsOneWidget);
  });

  testWidgets("an imported zip gets the report (with the zip's own intended_motion) but never a provider turn",
      (tester) async {
    final zip = _importZip(
      mates: [_importedMate],
      intended: [
        {'component': 'tube', 'motion': 'swivels'},
      ],
    );
    // `_runImportedZip` fails the test if the provider is asked anything; its handler gives constraint status for
    // whatever occurrence ids the placement run created.
    await _runImportedZip(
      tester,
      zip,
      statusFor: (ids) => {
        for (final entry in ids.asMap().entries)
          entry.value: entry.key == 0
              ? {'status': 'fixed', 'dof': 0, 'free_motions': []}
              : {
                  'status': 'under_constrained',
                  'dof': 1,
                  'free_motions': [
                    {'kind': 'spin', 'axis': [0.0, 1.0, 0.0], 'through': [3.0, 0.0, 0.0]},
                  ],
                },
      },
    );
    expect(find.byKey(const Key('aiModellingCompletenessReport')), findsOneWidget);
    expect(find.textContaining('free to spin about y (through (3, 0, 0)) (meant to move: "swivels")'), findsOneWidget);
  });
}

const _fixedMatesJson = '''
{"version": 1, "steps": [
  {"local_id": "m1", "kind": "mate", "type": "coincident", "references": [
    {"occurrence_id": "plate", "face_selector": {"direction": "+z"}},
    {"occurrence_id": "tube", "face_selector": {"direction": "-z"}}
  ]}
], "intended_motion": [{"component": "tube", "motion": "swivels"}]}''';

void matesRepairTests() {
  testWidgets('an imported zip whose mates failed offers the fix package and the import; the package names the zip\'s ids',
      (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await _runImportedZip(tester, _importZip(mates: [_importedMate]), failMateValidation: true);

    expect(find.byKey(const Key('aiModellingFixMatesExternal')), findsOneWidget);
    expect(find.byKey(const Key('aiModellingImportMates')), findsOneWidget);
    await tester.tap(find.byKey(const Key('aiModellingFixMatesExternal')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy text'));
    await tester.pumpAndSettle();

    expect(copied, isNotNull);
    expect(copied, contains('NONE of them were built'));
    expect(copied, contains('no such face'));
    expect(copied, contains('- `plate`: Mounting Plate (PLATE_001.didsa)'));
    expect(copied, contains('- `tube`: Support Tube (TUBE_001.didsa)'));
    expect(copied, contains('mates.json'));
  });

  testWidgets('"Import mates" rewrites the zip\'s local ids, builds the mates, checks again and saves over the same file',
      (tester) async {
    final run = await _runImportedZip(
      tester,
      _importZip(mates: [_importedMate]),
      failMateValidations: 1, // the zip's own mates fail once, the reply's do not
      pickMatesText: () async => _fixedMatesJson,
      statusFor: (ids) => {for (final id in ids) id: {'status': 'fully_constrained', 'dof': 0, 'free_motions': []}},
    );
    expect(run.requests, isNot(contains('POST /document/parts/part-3/mates')));

    await tester.tap(find.byKey(const Key('aiModellingImportMates')));
    await tester.pumpAndSettle();

    // The reply was validated with the real occurrence ids, not "plate" / "tube".
    final mateBody = run.validateBodies.last;
    final refIds = [for (final r in ((mateBody['steps'] as List).single as Map)['references'] as List) (r as Map)['occurrence_id'] as String];
    expect(refIds, everyElement(startsWith('existing:')));
    expect(run.requests, contains('POST /document/parts/part-3/mates'));
    // W3: saved straight to the name confirmed on the plan panel - no dialog.
    expect(find.textContaining(' as…'), findsNothing);
    expect(find.textContaining('Imported 1 mate added.'), findsOneWidget);
    expect(find.textContaining('meant to move: "swivels"'), findsNothing); // fully constrained: nothing free to annotate
    // Repaired: nothing left to fix.
    expect(find.byKey(const Key('aiModellingFixMatesExternal')), findsNothing);
  });

  testWidgets('"Import mates" refuses a file that is not mate steps only, and builds nothing', (tester) async {
    final run = await _runImportedZip(
      tester,
      _importZip(mates: [_importedMate]),
      failMateValidation: true,
      pickMatesText: () async =>
          '{"version": 1, "steps": [{"local_id": "a", "kind": "add_component", "relative_path": "PLATE_001.didsa"}]}',
    );
    await tester.tap(find.byKey(const Key('aiModellingImportMates')));
    await tester.pumpAndSettle();
    expect(find.textContaining('mate steps only'), findsOneWidget);
    expect(run.requests, isNot(contains('POST /document/parts/part-3/mates')));
  });

  testWidgets('a zip with free components after its mates offers the fix package listing them by local id',
      (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await _runImportedZip(
      tester,
      _importZip(mates: [_importedMate]),
      statusFor: (ids) => {
        for (final entry in ids.asMap().entries)
          entry.value: entry.key == 0
              ? {'status': 'fixed', 'dof': 0, 'free_motions': []}
              : {
                  'status': 'under_constrained',
                  'dof': 1,
                  'free_motions': [
                    {'kind': 'slide', 'direction': [1.0, 0.0, 0.0]},
                  ],
                },
      },
    );
    await tester.tap(find.byKey(const Key('aiModellingFixMatesExternal')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy text'));
    await tester.pumpAndSettle();

    expect(copied, contains('The mates are built and stay'));
    expect(copied, contains('`tube` (TUBE_001.didsa): free to slide along x'));
    expect(copied, contains('ONLY the mates that are missing'));
    // Built and fully held: no repair is offered at all.
  });

  testWidgets('a zip with no mates also offers the in-app AI, which gets the part plans and builds the mates',
      (tester) async {
    final sent = <List<AiChatMessage>>[];
    final run = await _runImportedZip(
      tester,
      _importZip(mates: const []),
      statusFor: (ids) => {for (final id in ids) id: {'status': 'fully_constrained', 'dof': 0, 'free_motions': []}},
      providerHandler: (transcript, _) async {
        sent.add(List.of(transcript));
        final ids = RegExp(r'existing:([0-9a-f-]{36})').allMatches(transcript.last.text).map((m) => m.group(1)!).toList();
        return AiTurnResult(
          assistantText: '```json\n{"version": 1, "steps": [{"local_id": "m1", "kind": "mate", "type": "coincident", '
              '"references": [{"occurrence_id": "existing:${ids[0]}", "face_selector": {"direction": "+z"}}, '
              '{"occurrence_id": "existing:${ids[1]}", "face_selector": {"direction": "-z"}}]}]}\n```',
        );
      },
    );
    expect(find.byKey(const Key('aiModellingAddMatesInApp')), findsOneWidget);
    await tester.tap(find.byKey(const Key('aiModellingAddMatesInApp')));
    await tester.pumpAndSettle();

    expect(sent, hasLength(1));
    final texts = sent.single.map((m) => m.text).toList();
    expect(texts.any((t) => t.contains('imported from a zip') && t.contains('"kind":"sketch"')), isTrue,
        reason: 'the model is given the part plans, since it did not write them');
    expect(texts.last, contains('Placed Components:'));
    expect(run.requests, contains('POST /document/parts/part-3/mates'));
    // W3: saved straight to the name confirmed on the plan panel - no dialog.
    expect(find.textContaining(' as…'), findsNothing);
    expect(find.textContaining('1 mate added.'), findsOneWidget);
  });
}

/// A zip with a sub-assembly (`sub_assemblies` in the manifest, `90_TUBE_ASM.json`): the parts, then the sub-assembly
/// built and saved on its own, then the top level placing it, with a mate into it by path.
void importedSubAssemblyTests() {
  testWidgets('an imported zip with a sub-assembly builds and saves it before the top level, which mates into it by path',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    Map<String, Object> plan(String id) => {
          'version': 1,
          'steps': [
            {'local_id': id, 'kind': 'sketch', 'plane': 'XY'},
          ],
        };
    final files = <String, Object>{
      '00_manifest.json': {
        'kind': 'part_manifest',
        'parts': [
          {'name': 'Mounting Plate', 'type_prefix': 'PLATE', 'summary': 'a plate'},
          {'name': 'Support Tube', 'type_prefix': 'TUBE', 'summary': 'a tube'},
        ],
        'sub_assemblies': [
          {'name': 'Tube unit', 'type_prefix': 'TUBE_ASM', 'summary': 'the tube on its own'},
        ],
      },
      '01_PLATE.json': plan('s1'),
      '02_TUBE.json': plan('s2'),
      '90_TUBE_ASM.json': {
        'version': 1,
        'steps': [
          {'local_id': 'tube', 'kind': 'add_component', 'relative_path': 'TUBE_001.didsa'},
        ],
      },
      '99_assembly.json': {
        'version': 1,
        'steps': [
          {'local_id': 'plate', 'kind': 'add_component', 'relative_path': 'PLATE_001.didsa'},
          {'local_id': 'unit', 'kind': 'add_component', 'relative_path': 'TUBE_ASM_001.didsa'},
          {
            'local_id': 'm1',
            'kind': 'mate',
            'type': 'coincident',
            'references': [
              {'occurrence_id': 'plate', 'face_selector': {'direction': '+z'}},
              {'occurrence_id': 'unit/tube', 'face_selector': {'direction': '-z'}},
            ],
          },
        ],
      },
    };
    final archive = Archive();
    for (final entry in files.entries) {
      final bytes = utf8.encode(jsonEncode(entry.value));
      archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
    }
    final zip = Uint8List.fromList(ZipEncoder().encode(archive));

    final base = _fullOrchestrationHandler();
    final validateBodies = <String, List<Map<String, dynamic>>>{};
    final imports = <String>[];
    final requests = <String>[];
    Future<http.Response> handler(http.Request request) async {
      final path = request.url.path;
      requests.add('${request.method} $path');
      if (path.endsWith('/ai-plan/validate')) {
        validateBodies.putIfAbsent(path, () => []).add(jsonDecode(request.body) as Map<String, dynamic>);
      }
      if (path == '/document/import/native') imports.add(request.body);
      if (path.endsWith('/mates') && request.method == 'POST') {
        return http.Response(
          jsonEncode({'id': 'mate-1', 'type': 'coincident', 'references': [], 'value': null, 'flipped': false}),
          201,
        );
      }
      if (path.contains('/occurrences/') && path.endsWith('/solve')) {
        return http.Response(
          jsonEncode({
            'id': 'occ',
            'transform': {'translation': [0, 0, 0], 'rotation_axis': [0, 0, 1], 'rotation_angle_degrees': 0},
          }),
          200,
        );
      }
      return base(request);
    }

    final storage = _FakeStorageService();
    await tester.pumpWidget(MaterialApp(
      home: AiModellingScreen(
        provider: _FakeAiProvider((_, __) async => fail('an imported zip must not ask the in-app provider anything')),
        documentApi: DocumentApiClient(httpClient: MockClient(handler)),
        sketchApi: SketchApiClient(httpClient: MockClient(handler)),
        storageService: storage,
        projectRoot: const DesktopProjectRoot('/tmp/project'),
        pickImportZip: () async => zip,
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Import plan from file (.json or .zip)'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('aiModellingManifestSubAssemblies')), findsOneWidget);
    // The sub-assembly's file name is its own row: a clash with another row disables Confirm, a free name is used.
    await tester.enterText(find.byKey(const Key('aiModellingManifestSubFile_0')), 'plate_001');
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(find.byKey(const Key('aiModellingManifestConfirm'))).onPressed, isNull);
    await tester.enterText(find.byKey(const Key('aiModellingManifestSubFile_0')), 'UNIT_A');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
    await tester.pumpAndSettle();

    // The parts are part-1 and part-2; the sub-assembly is part-3, saved under the name typed above before the top level.
    // W3: saved straight to the name confirmed on the plan panel - no dialog.
    expect(find.textContaining(' as…'), findsNothing);
    expect(storage.writtenFiles.keys, contains('UNIT_A.didsa'));
    expect(find.byKey(const Key('aiModellingSubAssemblyRow0')), findsOneWidget);

    // The top level (part-4) places the plate and the saved sub-assembly file, then mates into the sub-assembly's tube.
    final top = validateBodies['/document/parts/part-4/ai-plan/validate']!;
    expect([for (final s in top[0]['steps'] as List) (s as Map)['relative_path']], ['PLATE_001.didsa', 'UNIT_A.didsa']);
    final mate = (top[1]['steps'] as List).single as Map<String, dynamic>;
    final refs = [for (final r in mate['references'] as List) (r as Map)['occurrence_id'] as String];
    expect(refs[0], startsWith('existing:'));
    expect(refs[1], matches(RegExp(r'^existing:[^/]+/[^/]+$')));
    final segments = refs[1].substring('existing:'.length).split('/');
    // The outer id is the top level's placement of the sub-assembly; the inner one the sub-assembly's own tube.
    expect(imports.any((body) => body.contains(segments[0])), isTrue);
    expect(imports.any((body) => body.contains(segments[1])), isTrue, reason: 'the inner id comes from the sub-assembly build');
    expect(requests, contains('POST /document/parts/part-4/mates'));
    expect(find.textContaining(' as…'), findsNothing);
  });
}

/// A storage that keeps files per folder and can be told which folder "Change folder…" picks (W3).
class _FolderStorage extends _FakeStorageService {
  final Map<String, Set<String>> filesByFolder = {};
  final List<({String folder, String path})> writes = [];
  List<Object> picks = [];

  @override
  Future<List<String>> listFiles(ProjectRoot root, {String? extensionFilter}) async =>
      (filesByFolder[(root as DesktopProjectRoot).path] ?? {}).toList();

  @override
  Future<ProjectRoot> pickOrCreateProjectRoot({String suggestedName = 'didsa/projects'}) async {
    final next = picks.removeAt(0);
    if (next is ProjectRoot) return next;
    throw StorageException('cancelled');
  }

  @override
  Future<FileHandle> writeFile(ProjectRoot root, String relativePath, Uint8List bytes, {int? baseVersion}) {
    final folder = (root as DesktopProjectRoot).path;
    writes.add((folder: folder, path: relativePath));
    (filesByFolder[folder] ??= {}).add(relativePath);
    return super.writeFile(root, relativePath, bytes, baseVersion: baseVersion);
  }
}

/// Bug report 2026-12-18, W3: the plan panel names the files (prefix / suffix, per-row file names, the assembly's own
/// name) and the folder once, and the saves then run without asking.
void planPanelNamingTests() {
  // Pumps the screen, sends one message and leaves the plan panel open (a two-part manifest). [assemblyText] is the
  // assembly turn's reply; [onPartTurn] runs when part [n] (1-based) is asked for its plan.
  Future<List<String>> openPanel(
    WidgetTester tester,
    StorageService storage, {
    String assemblyText = _assemblyPlanText,
    void Function(int part)? onPartTurn,
  }) async {
    tester.view.physicalSize = const Size(900, 2800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final createdNames = <String>[];
    final handler = _fullOrchestrationHandler();
    final client = DocumentApiClient(
      httpClient: MockClient((request) async {
        if (request.url.path == '/document/parts' && request.method == 'POST') {
          createdNames.add((jsonDecode(request.body) as Map<String, dynamic>)['name'] as String);
        }
        return handler(request);
      }),
    );
    final sketchClient = SketchApiClient(httpClient: MockClient(_fullOrchestrationHandler()));
    var turnCount = 0;
    final provider = _FakeAiProvider((_, __) async {
      turnCount++;
      if (turnCount == 2 || turnCount == 3) onPartTurn?.call(turnCount - 1);
      return AiTurnResult(
        assistantText: switch (turnCount) {
          1 => _manifestText,
          2 || 3 => _onePartPlanText,
          _ => assemblyText,
        },
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        home: AiModellingScreen(
          provider: provider,
          documentApi: client,
          sketchApi: sketchClient,
          storageService: storage,
          projectRoot: const DesktopProjectRoot('/tmp/project'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Assembly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('aiModellingInput')), 'A plate and a tube');
    await tester.tap(find.byKey(const Key('aiModellingSend')));
    await tester.pumpAndSettle();
    return createdNames;
  }

  String fieldText(WidgetTester tester, String key) {
    final finder = find.byKey(Key(key));
    final widget = tester.widget(finder);
    return (widget is TextFormField ? widget.controller : (widget as TextField).controller)!.text;
  }

  Future<void> confirm(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('aiModellingManifestConfirm')));
    await tester.pumpAndSettle();
  }

  testWidgets('prefix and suffix name every file, the assembly keeps its typed name, and no save dialog opens',
      (tester) async {
    final storage = _FakeStorageService();
    final created = await openPanel(
      tester,
      storage,
      assemblyText: '''
```json
{"version": 1, "steps": [
  {"local_id": "ac1", "kind": "add_component", "relative_path": "P1-PLATE_001-A.didsa"},
  {"local_id": "ac2", "kind": "add_component", "relative_path": "P1-TUBE_001-A.didsa"}
]}
```''',
    );
    expect(fieldText(tester, 'aiModellingManifestFile_0'), 'PLATE_001');
    expect(fieldText(tester, 'aiModellingManifestAssemblyFile'), 'ASSEMBLY_001');
    expect(fieldText(tester, 'aiModellingManifestAssemblyName'), 'Assembly');

    await tester.enterText(find.byKey(const Key('aiModellingManifestFilePrefix')), 'P1-');
    await tester.enterText(find.byKey(const Key('aiModellingManifestFileSuffix')), '-A');
    await tester.pumpAndSettle();
    expect(fieldText(tester, 'aiModellingManifestFile_0'), 'P1-PLATE_001-A');
    expect(fieldText(tester, 'aiModellingManifestFile_1'), 'P1-TUBE_001-A');
    expect(fieldText(tester, 'aiModellingManifestAssemblyFile'), 'P1-ASSEMBLY_001-A');

    // An edited file name stops following the affixes (and the type prefix).
    await tester.enterText(find.byKey(const Key('aiModellingManifestFile_1')), 'MY_TUBE');
    await tester.enterText(find.byKey(const Key('aiModellingManifestFileSuffix')), '-B');
    await tester.pumpAndSettle();
    expect(fieldText(tester, 'aiModellingManifestFile_1'), 'MY_TUBE');
    expect(fieldText(tester, 'aiModellingManifestFile_0'), 'P1-PLATE_001-B');
    await tester.enterText(find.byKey(const Key('aiModellingManifestFile_1')), 'P1-TUBE_001-A');
    await tester.enterText(find.byKey(const Key('aiModellingManifestFileSuffix')), '-A');
    await tester.enterText(find.byKey(const Key('aiModellingManifestAssemblyName')), 'Frame');
    await tester.pumpAndSettle();

    await confirm(tester);

    expect(find.textContaining(' as…'), findsNothing);
    expect(find.text('Assembly ready'), findsOneWidget);
    expect(
      storage.writtenFiles.keys,
      unorderedEquals(['P1-PLATE_001-A.didsa', 'P1-TUBE_001-A.didsa', 'P1-ASSEMBLY_001-A.didsa']),
    );
    expect(created, ['Mounting Plate', 'Support Tube', 'Frame']);
    expect((await SharedPreferences.getInstance()).getStringList('ai_file_affixes:/tmp/project'), ['P1-', '-A']);
  });

  testWidgets('an invalid or duplicate file name disables Confirm', (tester) async {
    await openPanel(tester, _FakeStorageService());
    bool confirmEnabled() =>
        tester.widget<FilledButton>(find.byKey(const Key('aiModellingManifestConfirm'))).onPressed != null;
    expect(confirmEnabled(), isTrue);

    await tester.enterText(find.byKey(const Key('aiModellingManifestFile_1')), 'plate_001');
    await tester.pumpAndSettle();
    expect(find.text('Another file in this run has this name'), findsWidgets);
    expect(confirmEnabled(), isFalse);

    await tester.enterText(find.byKey(const Key('aiModellingManifestFile_1')), '../x');
    await tester.pumpAndSettle();
    expect(confirmEnabled(), isFalse);

    // Clearing the field gives it back its default name.
    await tester.enterText(find.byKey(const Key('aiModellingManifestFile_1')), '');
    await tester.pumpAndSettle();
    expect(confirmEnabled(), isTrue);
    expect(fieldText(tester, 'aiModellingManifestFile_1'), 'TUBE_001');

    await tester.enterText(find.byKey(const Key('aiModellingManifestFile_1')), 'TUBE_009');
    await tester.pumpAndSettle();
    expect(confirmEnabled(), isTrue);
  });

  testWidgets('a name that has become taken by save time opens the dialog for that file only', (tester) async {
    final storage = _FakeStorageService();
    await openPanel(
      tester,
      storage,
      // The first part's plan arrives; meanwhile a file with its confirmed name appears.
      onPartTurn: (part) {
        if (part == 1) storage.writtenFiles['PLATE_001.didsa'] = Uint8List(0);
      },
    );
    await confirm(tester);

    expect(find.text('Save "Mounting Plate" as…'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'PLATE_007');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    // The next part is saved without asking.
    expect(find.textContaining(' as…'), findsNothing);
    expect(storage.writtenFiles.keys, containsAll(['PLATE_007.didsa', 'TUBE_001.didsa']));
  });

  testWidgets('"Ask before saving each file" brings the dialogs back', (tester) async {
    final storage = _FakeStorageService();
    await openPanel(tester, storage);
    await tester.tap(find.byKey(const Key('aiModellingManifestAskEach')));
    await tester.pumpAndSettle();
    await confirm(tester);

    expect(find.text('Save "Mounting Plate" as…'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.text('Save "Support Tube" as…'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.text('Save assembly as…'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(storage.writtenFiles.keys, containsAll(['PLATE_001.didsa', 'TUBE_001.didsa', 'ASSEMBLY_001.didsa']));
  });

  testWidgets('Change folder re-checks the names and saves into the new folder; a cancelled pick changes nothing',
      (tester) async {
    final storage = _FolderStorage()
      ..filesByFolder['/tmp/project'] = {'PLATE_001.didsa'}
      ..picks = [StorageException('cancelled'), const DesktopProjectRoot('/fake/other')];
    await openPanel(tester, storage);
    expect(find.text('Saving to: project'), findsOneWidget);
    expect(fieldText(tester, 'aiModellingManifestFile_0'), 'PLATE_002');

    await tester.tap(find.byKey(const Key('aiModellingManifestChangeFolder')));
    await tester.pumpAndSettle();
    expect(find.text('Saving to: project'), findsOneWidget, reason: 'a cancelled pick changes nothing');

    await tester.tap(find.byKey(const Key('aiModellingManifestChangeFolder')));
    await tester.pumpAndSettle();
    expect(find.text('Saving to: other'), findsOneWidget);
    expect(fieldText(tester, 'aiModellingManifestFile_0'), 'PLATE_001', reason: 'the new folder has no PLATE files');

    await confirm(tester);

    expect(find.textContaining(' as…'), findsNothing);
    expect(storage.writes.map((w) => w.folder).toSet(), {'/fake/other'});
    expect(storage.writes.map((w) => w.path), containsAll(['PLATE_001.didsa', 'TUBE_001.didsa', 'ASSEMBLY_001.didsa']));
  });

  testWidgets('choosing an existing assembly shows "will update" and drops the assembly name and file rows',
      (tester) async {
    final storage = _FakeStorageService()..writtenFiles['Frame.didsa'] = Uint8List(0);
    await openPanel(tester, storage);
    expect(find.byKey(const Key('aiModellingManifestAssemblyFile')), findsOneWidget);

    await tester.tap(find.byKey(const Key('aiModellingManifestAssemblyTarget')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Insert into "Frame.didsa"').last);
    await tester.pumpAndSettle();

    expect(find.text('Assembly: will update Frame.didsa'), findsOneWidget);
    expect(find.byKey(const Key('aiModellingManifestAssemblyFile')), findsNothing);
    expect(find.byKey(const Key('aiModellingManifestAssemblyName')), findsNothing);
    expect(tester.widget<FilledButton>(find.byKey(const Key('aiModellingManifestConfirm'))).onPressed, isNotNull);
  });

  testWidgets('clearing an edited file name hands it back to its default', (tester) async {
    await openPanel(tester, _FakeStorageService());
    await tester.enterText(find.byKey(const Key('aiModellingManifestFile_0')), 'X');
    await tester.enterText(find.byKey(const Key('aiModellingManifestFile_0')), '');
    await tester.enterText(find.byKey(const Key('aiModellingManifestFileSuffix')), '-A');
    await tester.pumpAndSettle();
    expect(fieldText(tester, 'aiModellingManifestFile_0'), 'PLATE_001-A');
  });

  testWidgets('a folder without remembered affixes starts with none; typed affixes survive the late load',
      (tester) async {
    final storage = _FolderStorage()..picks = [const DesktopProjectRoot('/fake/other')];
    await openPanel(tester, storage);
    await tester.enterText(find.byKey(const Key('aiModellingManifestFilePrefix')), 'P2-');
    await tester.tap(find.byKey(const Key('aiModellingManifestChangeFolder')));
    await tester.pumpAndSettle();
    expect(fieldText(tester, 'aiModellingManifestFilePrefix'), '');
    expect(fieldText(tester, 'aiModellingManifestFile_0'), 'PLATE_001');
  });

  testWidgets('the last-used prefix and suffix are remembered per folder', (tester) async {
    SharedPreferences.setMockInitialValues({
      'ai_file_affixes:${const DesktopProjectRoot('/tmp/project').persistedKey}': ['P7-', '-X'],
    });
    await openPanel(tester, _FakeStorageService());
    expect(fieldText(tester, 'aiModellingManifestFilePrefix'), 'P7-');
    expect(fieldText(tester, 'aiModellingManifestFile_0'), 'P7-PLATE_001-X');
  });
}
