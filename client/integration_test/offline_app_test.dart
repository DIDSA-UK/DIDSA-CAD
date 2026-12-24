// The whole app with no server: from the tile on the home screen to a saved print file, sliced in the system's own web view.
// Only the system's file dialogs are left out.
//
//   flutter test integration_test/offline_app_test.dart -d linux     (or windows, or an Android emulator)
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/main.dart';
import 'package:didsa_cad_client/slicer/offline/gcode_safety.dart';
import 'package:didsa_cad_client/slicer/offline/offline_profiles.dart';
import 'package:didsa_cad_client/slicer/offline/offline_settings.dart';
import 'package:didsa_cad_client/slicer/saved_prints.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart' show XFile;
import 'package:shared_preferences/shared_preferences.dart';

import '../test/slicer_offline_shapes.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('from the tile to a saved, checked print file', (tester) async {
    SharedPreferences.setMockInitialValues({'battery_optimization_prompt_dismissed': true});
    await ApiConfig.load();
    final folder = Directory.systemTemp.createTempSync('offline-app');
    final dialogs = _Dialogs(File('${folder.path}/box.stl')..writeAsBytesSync(box(30, 20, 10).stl));
    FilePickerPlatform.instance = dialogs;
    final before = {for (final print in (await PrintStore.shared.all()).prints) print.id};
    addTearDown(() async {
      // The plate is in the app's own list by now: this one goes, and only this one.
      for (final print in (await PrintStore.shared.all()).prints) {
        if (!before.contains(print.id)) await PrintStore.shared.delete(print.id);
      }
      folder.deleteSync(recursive: true);
    });

    Finder key(String name) => find.byKey(ValueKey(name));
    // Each look draws the plate. An Android emulator draws it without a graphics card, beside the slicing, and ten times a second made the
    // whole of it stand still for 20 seconds, long enough to lose the test.
    final looksEvery = Duration(milliseconds: Platform.isAndroid ? 1000 : 100);
    Future<void> until(String what, bool Function() done) async {
      final watch = Stopwatch()..start();
      while (!done() && watch.elapsed < const Duration(minutes: 2)) {
        await tester.pump(looksEvery);
      }
      final texts = [for (final text in find.byType(Text).evaluate()) (text.widget as Text).data].nonNulls.join(' | ');
      expect(done(), isTrue, reason: 'waited too long for $what; on the screen: $texts');
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> tap(Finder what) async {
      await tester.ensureVisible(what);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(what);
      await tester.pump(const Duration(milliseconds: 300));
    }

    await tester.pumpWidget(const DidsaCadApp());
    await until('the tile', () => find.descendant(of: key('tile-slicer'), matching: find.text('Offline slicer')).evaluate().isNotEmpty);
    final watch = Stopwatch()..start();
    await tap(key('tile-slicer'));
    await until('the empty plate', () => key('open-first-part').evaluate().isNotEmpty);
    expect(tester.widget<Text>(key('which-slicer')).data, 'Offline slicer');
    await tap(key('open-first-part'));
    await until('the result', () => key('offline-note').evaluate().isNotEmpty && tester.widget<ButtonStyleButton>(key('save').first).onPressed != null);
    print('WEBVIEW ${Platform.operatingSystem}: from the tile to the result ${watch.elapsedMilliseconds} ms'); // ignore: avoid_print
    await tap(key('save').first);
    await until('the file', () => key('after-save').evaluate().isNotEmpty);
    expect(tester.widget<Text>(key('first-print')).data, allOf(contains(kNotYetPrinted), contains('Stay with the print')));

    expect(dialogs.name, endsWith('.gcode'));
    final text = utf8.decode(dialogs.saved!);
    final printer = offlinePrinter(kOfflineEnder)!;
    final usual = OfflineSettings.check(const {}, offlineDefaults(printer, kOfflineFilaments.first, 'offline-standard'), printer);
    // What is saved passes the app's check once more, on its own.
    checkGcode(
      const LineSplitter().convert(text),
      SafetyLimits(
        width: printer.outline[2].x,
        depth: printer.outline[2].y,
        height: printer.heightMm,
        nozzleC: printer.maxNozzleC,
        bedC: printer.maxBedC,
        speedMmS: printer.maxSpeedMmS!,
        accelerationMmS2: printer.maxAccelerationMmS2!,
        nozzleMm: printer.nozzleMm,
        retractionMm: usual.number('retraction_mm'),
        retractionSpeedMmS: usual.number('retraction_speed_mm_s'),
      ),
    );
    if (Platform.environment['DIDSA_KEEP'] case final keep?) File('$keep/${dialogs.name}').writeAsStringSync(text);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  }, timeout: const Timeout(Duration(minutes: 8)));
}

class _Dialogs extends FilePickerPlatform {
  _Dialogs(this.model);

  final File model;
  String? name;
  Uint8List? saved;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async =>
      _Picked(model);

  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    name = fileName;
    saved = bytes;
    return Uri.file(fileName);
  }
}

final class _Picked extends PlatformFile {
  _Picked(this._file);

  final File _file;

  @override
  String get name => _file.uri.pathSegments.last;
  @override
  Uri get uri => _file.uri;
  @override
  XFile get xFile => XFile(_file.path);
  @override
  int? lengthSync() => _file.lengthSync();
  @override
  Future<int?> length() => _file.length();
  @override
  Future<Uint8List> readAsBytes() => _file.readAsBytes();
  @override
  Stream<Uint8List> readAsByteStream() => _file.openRead().map(Uint8List.fromList);
}
