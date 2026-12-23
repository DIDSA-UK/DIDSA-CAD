/// Getting files in and out: choosing a model, saving and sharing the finished print file.
library;

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../storage/picked_file.dart';

typedef PickedModel = ({String path, String name, String extension});

/// Asks for a model file. Null when the user changed their mind.
Future<PickedModel?> pickModelFile() async {
  // Any file: Android does not know these types, and would grey them all out.
  final file = await FilePicker.pickFile(type: FileType.any);
  if (file == null) return null;
  return (path: await localPathForPickedFile(file), name: file.name, extension: (file.extension ?? '').toLowerCase());
}

/// On a phone the save dialog takes the file through a small block of memory, which a very large one would overflow and close the app.
/// Sharing hands over only its path.
const int kMostToSaveOnPhone = 32 * 1024 * 1024;

/// [offered]: handed to the system to share, which does not say what came of it.
enum SaveOutcome { saved, shared, offered, cancelled }

/// The sharing library cannot share files on Linux.
final bool canSharePrintFiles = !Platform.isLinux;

/// Lets the user put [file] somewhere, under [name].
Future<SaveOutcome> savePrintFile(File file, String name) async {
  if ((Platform.isAndroid || Platform.isIOS) && await file.length() > kMostToSaveOnPhone) return sharePrintFile(file, name);
  final to = await FilePicker.saveFile(dialogTitle: 'Save the print file', fileName: name, bytes: await file.readAsBytes());
  return to == null ? SaveOutcome.cancelled : SaveOutcome.saved;
}

Future<SaveOutcome> sharePrintFile(File file, String name) async {
  final kept = await keepForSharing(file, name, await getTemporaryDirectory(), DateTime.now());
  final result = await SharePlus.instance.share(ShareParams(files: [XFile(kept.path, name: name)], subject: name));
  return switch (result.status) {
    ShareResultStatus.success => SaveOutcome.shared,
    ShareResultStatus.dismissed => SaveOutcome.cancelled,
    ShareResultStatus.unavailable => SaveOutcome.offered,
  };
}

/// Moves [file] out of the slicer's own folder, which goes when its screen is closed: the app it is shared with may read it later than that.
/// Files shared more than a day before [now] are cleared away.
Future<File> keepForSharing(File file, String name, Directory temporary, DateTime now) async {
  final folder = await Directory('${temporary.path}${Platform.pathSeparator}shared-print-files').create(recursive: true);
  await for (final old in folder.list()) {
    try {
      if (now.difference((await old.stat()).modified) > const Duration(days: 1)) await old.delete(recursive: true);
    } on FileSystemException {
      // Still in use, or gone already.
    }
  }
  return file.rename('${(await folder.createTemp()).path}${Platform.pathSeparator}$name');
}
