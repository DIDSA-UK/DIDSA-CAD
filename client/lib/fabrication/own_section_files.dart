import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

import '../slicer/slicer_files.dart' show pickSmallText;

/// The text of a file of sections the user picks; null when they pick none. Replaced by tests.
Future<String?> Function() pickSectionsText =
    () => pickSmallText(most: 4 * 1024 * 1024, tooLarge: 'This file is too large to be sections.');

/// Saves [bytes] where the user says. False when they say nowhere. Replaced by tests.
Future<bool> Function(String name, Uint8List bytes) saveSectionsFile = (name, bytes) async =>
    await FilePicker.saveFile(dialogTitle: 'Save the sections', fileName: name, bytes: bytes) != null;

/// [name] as part of a file's name.
String sectionsFileName(String name) {
  final safe = name.replaceAll(RegExp(r'[^\p{L}\p{N} ._-]', unicode: true), '_').trim();
  return '${safe.isEmpty ? 'sections' : safe}.sections.json';
}
