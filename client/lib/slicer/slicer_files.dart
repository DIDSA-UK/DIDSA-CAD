/// Getting files in and out: choosing a model, saving and sharing the finished print file.
library;

import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../storage/picked_file.dart';

/// Asks for a small file, such as a printer somebody sent, and gives its text. Null when the user changed their mind. Throws a [FormatException]
/// for one that is too large, which is [tooLarge], or no text.
Future<String?> pickSmallText({required int most, String tooLarge = 'This file is too large to be a printer or a filament.'}) async {
  final picked = await FilePicker.pickFile(type: FileType.any);
  if (picked == null) return null;
  final file = File(await localPathForPickedFile(picked));
  if (await file.length() > most) throw FormatException(tooLarge);
  final bytes = await file.readAsBytes();
  try {
    return utf8.decode(bytes);
  } on FormatException {
    throw const FormatException('This file is not text.');
  }
}

typedef PickedModel = ({String path, String name, String extension});

/// Asks for a model file. Null when the user changed their mind.
Future<PickedModel?> pickModelFile() async {
  // Any file: Android does not know these types, and would grey them all out.
  final file = await FilePicker.pickFile(type: FileType.any);
  if (file == null) return null;
  return (path: await localPathForPickedFile(file), name: file.name, extension: (file.extension ?? '').toLowerCase());
}

/// Asks for several files. Null when the user changed their mind.
Future<List<PickedModel>?> pickMoreFiles() async {
  final files = await FilePicker.pickFiles(type: FileType.any);
  if (files.isEmpty) return null;
  return [for (final file in files) (path: await localPathForPickedFile(file), name: file.name, extension: (file.extension ?? '').toLowerCase())];
}

/// On a phone the save dialog takes the file through a small block of memory, which a very large one would overflow and close the app.
/// Sharing hands over only its path.
const int kMostToSaveOnPhone = 32 * 1024 * 1024;

/// [offered]: handed to the system to share, which does not say what came of it.
enum SaveOutcome { saved, shared, offered, cancelled }

/// The sharing library cannot share files on Linux.
final bool canSharePrintFiles = !Platform.isLinux;

/// Lets the user put [file] somewhere, under [name].
Future<SaveOutcome> savePrintFile(File file, String name, {String title = 'Save the print file'}) async {
  if ((Platform.isAndroid || Platform.isIOS) && await file.length() > kMostToSaveOnPhone) return sharePrintFile(file, name);
  final to = await FilePicker.saveFile(dialogTitle: title, fileName: name, bytes: await file.readAsBytes());
  return to == null ? SaveOutcome.cancelled : SaveOutcome.saved;
}

Future<SaveOutcome> sharePrintFile(File file, String name) async {
  // On Android the sharing library makes a copy of its own.
  final kept = Platform.isAndroid ? file : await keepForSharing(file, name, await getTemporaryDirectory(), DateTime.now());
  var outcome = SaveOutcome.cancelled;
  try {
    final result = await SharePlus.instance.share(ShareParams(files: [XFile(kept.path, name: name)], subject: name));
    outcome = switch (result.status) {
      ShareResultStatus.success => SaveOutcome.shared,
      ShareResultStatus.dismissed => SaveOutcome.cancelled,
      ShareResultStatus.unavailable => SaveOutcome.offered,
    };
  } finally {
    if (outcome == SaveOutcome.cancelled && kept.path != file.path) await kept.parent.delete(recursive: true).then((_) {}, onError: (_) {});
  }
  return outcome;
}

/// Makes a file called [name] in a folder of its own under [temporary], lets [give] hand it over, and clears it away.
Future<SaveOutcome> giveFile(Directory temporary, String name, Future<void> Function(File file) write, Future<SaveOutcome> Function(File file, String name) give) async {
  final folder = await temporary.createTemp(kSlicerFolder);
  try {
    final file = File('${folder.path}${Platform.pathSeparator}$name');
    await write(file);
    return await give(file, name);
  } finally {
    // Shared files have been moved out of it.
    await folder.delete(recursive: true).then((_) {}, onError: (_) {});
  }
}

/// How the slicer's own folders among the temporary files begin: one for each visit to its screen, and one for each shared file.
/// Not `didsa-slicer-`: that is the server's, which may run on the same PC.
const String kSlicerFolder = 'didsa-app-slicer-';
const String _sharedFolder = '${kSlicerFolder}shared-';

/// Moves [file] out of the slicer's own folder, which goes when its screen is closed: the app it is shared with may read it later than that.
Future<File> keepForSharing(File file, String name, Directory temporary, DateTime now) async {
  await clearOldSlicerFiles(temporary, now);
  return file.rename('${(await temporary.createTemp(_sharedFolder)).path}${Platform.pathSeparator}$name');
}

/// Folders that something in this app still works in: they are never old.
final Set<String> slicerFoldersInUse = {};

/// Clears away what the slicer left more than a day before [now]: shared files, and the rest when the app was closed before it could tidy up.
Future<void> clearOldSlicerFiles(Directory temporary, DateTime now) async {
  try {
    await for (final old in temporary.list()) {
      if (old is! Directory || !old.path.split(Platform.pathSeparator).last.startsWith(kSlicerFolder) || slicerFoldersInUse.contains(old.path)) continue;
      try {
        if (now.difference((await old.stat()).modified) > const Duration(days: 1)) await old.delete(recursive: true);
      } on FileSystemException {
        // Still in use, or gone already.
      }
    }
  } on FileSystemException {
    // Not worth stopping for.
  }
}
