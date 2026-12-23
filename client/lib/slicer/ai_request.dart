/// What an AI is asked: the text, and the files that go with it. No drawing, no network.
///
/// Everything in it is a number, a name or a sentence the user can read before it goes. It never holds a key, an address or the path of a
/// file: [whatMustNotGo] looks through all that was typed or named by hand, and nothing else in it comes from this device but sizes.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'ai_answer.dart';

/// One thing the AI may change. [value] is what it is now, [usual] what the profile has, if that is known to be another.
class AskedSetting {
  const AskedSetting({required this.name, required this.label, required this.help, this.unit = '', this.value, this.usual, this.low, this.high, this.whole = false, this.words = const [], this.follows});

  final String name;
  final String label;
  final String help;
  final String unit;
  final Object? value;
  final Object? usual;
  final double? low;
  final double? high;
  final bool whole;

  /// Empty for a number.
  final List<({String value, String label, String help})> words;
  final String? follows;

  Map<String, Object> toJson() => {
        'name': name,
        'called': label,
        if (help.isNotEmpty) 'meaning': help,
        if (unit.isNotEmpty) 'unit': unit,
        if (value case final now?) 'now': _tidy(now),
        if (usual case final usual? when usual != value) 'usual': _tidy(usual),
        if (words.isEmpty) ...{
          if (low case final low?) 'lowest': _tidy(low),
          if (high case final high?) 'highest': _tidy(high),
          if (whole) 'whole_number': true,
        } else
          'one_of': {for (final word in words) word.value: [word.label, if (word.help.isNotEmpty) word.help].join('. ')},
        if (follows case final leader?) 'changes_along_with': leader,
      };
}

Object _tidy(Object value) => switch (value) {
      final double n when n == n.roundToDouble() && n.abs() < 1e9 => n.round(),
      final num n => (n * 1000).round() / 1000,
      _ => value,
    };

/// A part on the plate, as it stands there. It has no name: that may say more than the user means to tell.
class AskedPart {
  const AskedPart({required this.size, required this.copies, this.volumeCm3, this.overhangCm2});

  /// Width, depth and height in mm.
  final List<double> size;
  final int copies;

  /// Null when the shape in hand is only thinned out for drawing.
  final double? volumeCm3;

  /// How much of it faces down flatter than 45 degrees, as seen from below, but for what lies on the plate.
  final double? overhangCm2;

  Map<String, Object> toJson() => {
        'width_depth_height_mm': [for (final n in size) _tidy(n)],
        'copies': copies,
        if (volumeCm3 case final n?) 'volume_cm3': _tidy(n),
        if (overhangCm2 case final n?) 'overhangs_below_45_degrees_cm2': _tidy(n),
      };
}

/// The volume in cm³, and the area in cm² that hangs over nothing, of [mesh] (nine numbers for each triangle, mm) moved by [m] (12 numbers,
/// the first three rows of a matrix).
({double volume, double overhang}) measured(Float32List mesh, List<double> m) {
  var volume = 0.0, overhang = 0.0;
  // In a mirror every triangle runs the other way round, and what faces down seems to face up.
  final mirrored = m[0] * (m[5] * m[10] - m[6] * m[9]) - m[1] * (m[4] * m[10] - m[6] * m[8]) + m[2] * (m[4] * m[9] - m[5] * m[8]) < 0;
  final p = Float64List(9);
  for (var t = 0; t + 8 < mesh.length; t += 9) {
    for (var k = 0; k < 9; k += 3) {
      final x = mesh[t + k], y = mesh[t + k + 1], z = mesh[t + k + 2];
      p[k] = m[0] * x + m[1] * y + m[2] * z;
      p[k + 1] = m[4] * x + m[5] * y + m[6] * z;
      p[k + 2] = m[8] * x + m[9] * y + m[10] * z + m[11];
    }
    final ax = p[3] - p[0], ay = p[4] - p[1], az = p[5] - p[2], bx = p[6] - p[0], by = p[7] - p[1], bz = p[8] - p[2];
    final nx = ay * bz - az * by, ny = az * bx - ax * bz, nz = ax * by - ay * bx, down = mirrored ? nz : -nz;
    volume += p[0] * nx + p[1] * ny + p[2] * nz;
    final length2 = nx * nx + ny * ny + nz * nz;
    if (down > 0 && nz * nz > 0.5001 * length2 && (p[2] > 0.3 || p[5] > 0.3 || p[8] > 0.3)) overhang += down / 2;
  }
  return (volume: volume.abs() / 6000, overhang: overhang / 100);
}

typedef AskedFile = ({String name, Uint8List bytes});

class AiRequest {
  const AiRequest({
    required this.job,
    required this.printer,
    this.filament = '',
    this.wanted = '',
    this.wish = '',
    this.facts = const {},
    this.settings = const [],
    this.parts = const [],
    this.pictures = const [],
    this.models = const [],
  });

  final AiJob job;

  /// The names an answer has to give back.
  final String printer;
  final String filament;

  /// The new printer or filament, as the user calls it.
  final String wanted;

  /// What matters to the user, in their words.
  final String wish;

  /// What is known of the printer and the filament, and of the last slice.
  final Map<String, Object> facts;
  final List<AskedSetting> settings;
  final List<AskedPart> parts;

  /// PNG.
  final List<Uint8List> pictures;

  /// STL. Only for the files, and none when they are too large.
  final List<Uint8List> models;

  Map<String, Object> get _request => {
        'task': job.name,
        'for': {'printer': printer, if (job != AiJob.printer) 'filament': filament},
        if (wanted.isNotEmpty) 'wanted': wanted,
        if (wish.isNotEmpty) 'what_matters': wish,
        ...facts,
        if (parts.isNotEmpty) 'parts': [for (final part in parts) part.toJson()],
      };

  Map<String, Object> get _profile => {for (final setting in settings) if (setting.value case final now?) setting.name: _tidy(now)};

  String get _task => switch (job) {
        AiJob.tune => 'Suggest better settings for this print. The printer and the filament stay as they are. Go by what matters to the user, the size and shape of the parts, and what the filament needs.',
        AiJob.filament => 'Suggest the numbers for a filament the user has, named under "wanted". The numbers given are those of the filament it is based on, named under "for".',
        AiJob.printer =>
          'Give the numbers of a printer the user has, named under "wanted". The numbers given are those of the printer it is based on, named under "for". Its start and end code cannot be changed, so do not send any.',
      };

  String get _care => switch (job) {
        AiJob.tune => 'Change only what makes a real difference: a few settings, not all of them.',
        AiJob.filament => "Go by what the maker of the filament says. If you don't know that, stay close to what is usual for the kind of plastic, and say so under \"why\".",
        AiJob.printer => "Go by the maker's own figures. If you are not sure of a size or a highest temperature, leave it out: do not guess. The user checks each one against the printer.",
      };

  /// How to answer. The same for the files and for an AI that is asked at once.
  String get instructions {
    final example = const JsonEncoder.withIndent('  ').convert({
      kAnswerMark: kAnswerVersion,
      'task': job.name,
      'for': _request['for'],
      'changes': [
        {'name': settings.firstOrNull?.name ?? 'name', 'to': settings.firstOrNull?.value ?? 0, 'why': 'One line of plain text for the user.'},
      ],
    });
    return '''
$_task

$_care

## How to answer

With one JSON object of exactly this shape. If you can make files, call it `slicer_profile.json`. If not, put it in one ```json block.

```json
$example
```

- "for" is given back just as it is here.
- "name" is one of the names in the list of settings, each at most once. Nothing else can be changed.
- "to" is a number within "lowest" and "highest", in the unit given, or one of the words under "one_of". Never a sum, a range or a unit.
- "why" is one short line in plain words, for somebody who is not an expert.
- Leave out whatever stays as it is.
- No other fields, no comments, and no G-code, scripts, links or file names anywhere. The app refuses an answer that has any other field.

The app checks every number, shows each one to the user, and uses nothing before they agree.''';
  }

  static const JsonEncoder _pretty = JsonEncoder.withIndent('  ');

  /// One line for each setting: the whole of it is read by a person first.
  String get _reference => '[\n${[for (final setting in settings) '  ${jsonEncode(setting.toJson())}'].join(',\n')}\n]';

  /// All of it as one message, for an AI that is asked at once. The pictures go beside it.
  String get message => '''
# A request from DIDSA CAD's slicer for 3D printing

$instructions

## The request

```json
${_pretty.convert(_request)}
```

## The settings that can be changed, as they are now

```json
$_reference
```''';

  /// The same as files, for any other AI.
  List<AskedFile> get files {
    AskedFile text(String name, String text) => (name: name, bytes: utf8.encode('$text\n'));
    return [
      text('README_FOR_AI.md', '''
# A request from DIDSA CAD's slicer for 3D printing

$instructions

## The files

- `request.json`: what is asked, and what is known of the printer, the filament and the parts.
- `base_profile.json`: every setting as it is now.
- `settings_reference.json`: every setting that can be changed: its meaning, its unit and how far it goes.
${[
        if (models.isNotEmpty) '- `part-1.stl` and so on: the parts, in millimetres. They may lie another way there than on the plate.',
        if (pictures.isNotEmpty) '- `picture-1.png` and so on: the parts as they stand on the plate, from two sides.',
      ].join('\n')}
If something you need is not there, ask the user first. Then answer as above.'''),
      text('request.json', _pretty.convert(_request)),
      text('base_profile.json', _pretty.convert(_profile)),
      text('settings_reference.json', _reference),
      for (final (i, bytes) in models.indexed) (name: 'part-${i + 1}.stl', bytes: bytes),
      for (final (i, bytes) in pictures.indexed) (name: 'picture-${i + 1}.png', bytes: bytes),
    ];
  }

  Uint8List toZip() {
    final all = Archive();
    for (final file in files) {
      all.addFile(ArchiveFile(file.name, file.bytes.length, file.bytes));
    }
    return Uint8List.fromList(ZipEncoder().encode(all));
  }
}

final RegExp _address = RegExp(r'[a-z][a-z0-9+.-]*://|\bwww\.|\b\d{1,3}(\.\d{1,3}){3}\b|\blocalhost\b|[^\s@]+@[^\s@]+\.[a-z]{2,}', caseSensitive: false);
final RegExp _path = RegExp(r'\b[a-z]:[\\/]|\\\\\w|(^|[\s"(=])~?/(home|users|storage|sdcard|mnt|media|data|var|tmp|private|etc|opt|root)\b', caseSensitive: false);
final RegExp _key = RegExp(r'\b(sk|pk|ghp|gho|xox[a-z]|AIza)[-_a-zA-Z0-9]{16,}');

/// Why [text], which the user typed or named, must not go to an AI, or null. [secrets] are the keys and addresses this app knows.
String? whatMustNotGo(String text, {Iterable<String> secrets = const []}) {
  final plain = text.toLowerCase();
  for (final secret in secrets) {
    final said = secret.trim().toLowerCase();
    // A very short one could be any word.
    if (said.length >= 4 && RegExp('(^|[^a-z0-9])${RegExp.escape(said)}(\$|[^a-z0-9])').hasMatch(plain)) return 'There is a key or an address of your server in it.';
  }
  if (_key.hasMatch(text)) return 'There is something in it that looks like a key.';
  if (_address.hasMatch(text)) return 'There is an address in it.';
  if (_path.hasMatch(text)) return 'There is the path of a file in it.';
  return null;
}
