/// Getting files in and out: choosing a model, saving and sharing the finished print file.
library;

import 'dart:io';

import 'package:file_picker/file_picker.dart';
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

enum SaveOutcome { saved, shared, cancelled }

/// Lets the user put [file] somewhere, under [name].
Future<SaveOutcome> savePrintFile(File file, String name) async {
  if ((Platform.isAndroid || Platform.isIOS) && await file.length() > kMostToSaveOnPhone) return sharePrintFile(file, name);
  final to = await FilePicker.saveFile(dialogTitle: 'Save the print file', fileName: name, bytes: await file.readAsBytes());
  return to == null ? SaveOutcome.cancelled : SaveOutcome.saved;
}

Future<SaveOutcome> sharePrintFile(File file, String name) async {
  final result = await SharePlus.instance.share(ShareParams(files: [XFile(file.path, name: name)], subject: name));
  return result.status == ShareResultStatus.dismissed ? SaveOutcome.cancelled : SaveOutcome.shared;
}
