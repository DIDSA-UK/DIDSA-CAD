import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:didsa_cad_client/viewport3d/save_all_dialog.dart';

/// Bug report 2026-12-18 (W2): the one Save All dialog.
void main() {
  SaveAllDialogResult? picked;
  var closed = false;

  Future<void> open(WidgetTester tester, List<SaveAllPart> parts, {List<String> existing = const []}) async {
    picked = null;
    closed = false;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async {
              picked = await showSaveAllDialog(context, folderName: 'Gearbox', parts: parts, existingFiles: existing);
              closed = true;
            },
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  const newPart = SaveAllPart(partId: 'n', name: 'Bracket', relativePath: 'Bracket.didsa', status: SaveAllStatus.newFile);
  const changedPart = SaveAllPart(partId: 'c', name: 'Shaft', relativePath: 'Shaft.didsa', status: SaveAllStatus.changed);
  const unchangedPart = SaveAllPart(partId: 'u', name: 'Gear', relativePath: 'Gear.didsa', status: SaveAllStatus.unchanged);
  const diskPart = SaveAllPart(partId: 'd', name: 'Case', relativePath: 'Case.didsa', status: SaveAllStatus.changedOnDisk);

  FilledButton saveButton(WidgetTester tester) => tester.widget<FilledButton>(find.byKey(const ValueKey('save-all-save')));

  testWidgets('rows show the Part name, file name and status; the header names the folder', (tester) async {
    await open(tester, [newPart, changedPart, unchangedPart, diskPart]);
    expect(find.text('Save all in Gearbox'), findsOneWidget);
    for (final entry in {'n': 'new', 'c': 'changed', 'u': 'unchanged', 'd': 'changed on disk'}.entries) {
      expect(tester.widget<Text>(find.byKey(ValueKey('save-all-status-${entry.key}'))).data, entry.value);
    }
    // Only the new row has an editable file name.
    expect(find.byKey(const ValueKey('save-all-file-n')), findsOneWidget);
    expect(find.byKey(const ValueKey('save-all-file-c')), findsNothing);
    expect(find.text('Shaft.didsa'), findsOneWidget);
    expect(find.text('Change folder'), findsNothing);
  });

  testWidgets('unchanged rows are not counted or written; the button counts the rest', (tester) async {
    await open(tester, [newPart, changedPart, unchangedPart]);
    expect(find.text('Save 2 files'), findsOneWidget);
    expect(find.text('1 unchanged, not written'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('save-all-save')));
    await tester.pumpAndSettle();
    expect(picked!.pathByPartId, {'n': 'Bracket.didsa', 'c': 'Shaft.didsa'});
    expect(picked!.skippedChangedPaths, isEmpty);
  });

  testWidgets('a duplicate or invalid new name shows red and disables Save', (tester) async {
    await open(tester, [
      newPart,
      const SaveAllPart(partId: 'n2', name: 'Bracket 2', relativePath: 'Bracket 2.didsa', status: SaveAllStatus.newFile),
      changedPart,
    ]);
    expect(saveButton(tester).onPressed, isNotNull);
    await tester.enterText(find.byKey(const ValueKey('save-all-file-n2')), 'Bracket');
    await tester.pump();
    expect(find.textContaining('Another file in this save'), findsNWidgets(2));
    expect(saveButton(tester).onPressed, isNull);
    // The name of an unchanged or changed row counts too.
    await tester.enterText(find.byKey(const ValueKey('save-all-file-n2')), 'shaft');
    await tester.pump();
    expect(saveButton(tester).onPressed, isNull);
    await tester.enterText(find.byKey(const ValueKey('save-all-file-n2')), '../x');
    await tester.pump();
    expect(find.text('Path cannot contain ".."'), findsOneWidget);
    expect(saveButton(tester).onPressed, isNull);
    await tester.enterText(find.byKey(const ValueKey('save-all-file-n2')), 'Clip');
    await tester.pump();
    expect(saveButton(tester).onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey('save-all-save')));
    await tester.pumpAndSettle();
    expect(picked!.pathByPartId['n2'], 'Clip.didsa');
  });

  testWidgets('a name that exists in the folder is noted, not refused', (tester) async {
    await open(tester, [newPart], existing: ['bracket.didsa']);
    expect(find.text('A file of this name exists and will be replaced'), findsOneWidget);
    expect(saveButton(tester).onPressed, isNotNull);
  });

  testWidgets('a changed-on-disk row defaults to Keep theirs and is not written', (tester) async {
    await open(tester, [changedPart, diskPart]);
    expect(find.text('Save 1 file'), findsOneWidget);
    expect(find.text('1 kept as on disk'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('save-all-save')));
    await tester.pumpAndSettle();
    expect(picked!.pathByPartId, {'c': 'Shaft.didsa'});
    expect(picked!.skippedChangedPaths, {'Case.didsa'});
  });

  testWidgets('Overwrite writes a changed-on-disk row and counts it', (tester) async {
    await open(tester, [changedPart, diskPart]);
    await tester.tap(find.byKey(const ValueKey('save-all-overwrite-d')));
    await tester.pump();
    expect(find.text('Save 2 files'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('save-all-save')));
    await tester.pumpAndSettle();
    expect(picked!.pathByPartId, {'c': 'Shaft.didsa', 'd': 'Case.didsa'});
    expect(picked!.skippedChangedPaths, isEmpty);
  });

  testWidgets('a Part that shared a file is a new row, reported as renamed', (tester) async {
    await open(tester, [
      const SaveAllPart(partId: 'a', name: 'Arm', relativePath: 'Arm 2.didsa', status: SaveAllStatus.newFile, sharesFileWith: 'Root'),
    ]);
    expect(find.textContaining('Shares a file with Root'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('save-all-save')));
    await tester.pumpAndSettle();
    expect(picked!.renamedPartIds, {'a'});
  });

  testWidgets('Cancel returns null; nothing to write disables Save', (tester) async {
    await open(tester, [unchangedPart]);
    expect(saveButton(tester).onPressed, isNull);
    await tester.tap(find.byKey(const ValueKey('save-all-cancel')));
    await tester.pumpAndSettle();
    expect(closed, isTrue);
    expect(picked, isNull);
  });

  testWidgets('Save all as copies closes the dialog, writes nothing and calls back', (tester) async {
    var copiesAsked = false;
    picked = null;
    closed = false;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async {
              picked = await showSaveAllDialog(context,
                  folderName: 'Gearbox', parts: const [newPart], existingFiles: const [], onSaveAllAsCopies: () => copiesAsked = true);
              closed = true;
            },
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('save-all-as-copies')));
    await tester.pumpAndSettle();
    expect(copiesAsked, isTrue);
    expect(closed, isTrue);
    expect(picked, isNull);
  });

  testWidgets('without a callback there is no Save all as copies button', (tester) async {
    await open(tester, [newPart]);
    expect(find.byKey(const ValueKey('save-all-as-copies')), findsNothing);
  });
}
