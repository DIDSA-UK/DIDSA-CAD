/// The plates kept on this device: each print in a folder of its own, with its models, so that it opens again with no server.
///
/// `print.json` is written beside the old one and then takes its place, and a model is deleted only when no `print.json` names it any more:
/// closed at any moment, the app finds either the old plate or the new one. Nothing here names a server's address, a key or a session.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:path_provider/path_provider.dart';

import 'design_link.dart';
import 'part_placement.dart' show Turn3;
import 'slicer_api.dart';
import 'slicer_part.dart' show ModelUnit;

/// Raised when an older app could not read the file any more.
const int kPrintVersion = 1;

/// The oldest go by themselves beyond these. The one that is open never does, and its size does not count.
const int kMostPrints = 30;
const int kMostPrintBytes = 500 * 1024 * 1024;

typedef SavedModel = ({String file, String name, ModelUnit unit});

/// One part as saved. [model] is its place in [SavedPrint.models]; x and y are measured from the middle of the plate.
typedef SavedPart = ({
  int model,
  String name,
  int link,
  bool kept,
  Turn3 tilt,
  double scale,
  bool mirrored,
  double turn,
  double x,
  double y,
  DesignSource? source,
});

/// What was chosen, and enough of what the server said about it to show the plate without the server.
class SavedSetup {
  const SavedSetup({required this.printer, required this.filament, required this.quality, required this.defaults, required this.changed, this.elsewhere = const {}, required this.rung, required this.matters});

  factory SavedSetup.fromJson(Map<String, dynamic> json) {
    final printer = PrinterDetails.fromJson(json['printer'] as Map<String, dynamic>);
    if (printer.outline.length < 3) throw const FormatException('no plate');
    return SavedSetup(
      printer: printer,
      filament: Filament.fromJson(json['filament'] as Map<String, dynamic>),
      quality: PrintQuality.fromJson(json['quality'] as Map<String, dynamic>),
      defaults: SlicerDefaults.fromJson(json['defaults'] as Map<String, dynamic>),
      changed: _values(json['changed'] as Map<String, dynamic>),
      elsewhere: _values(json['elsewhere'] as Map<String, dynamic>? ?? const {}),
      rung: (json['rung'] as num).toInt(),
      matters: json['matters'] as String,
    );
  }

  static Map<String, Object> _values(Map<String, dynamic> json) => {
        for (final e in json.entries)
          if (e.value is num || e.value is String) e.key: e.value as Object,
      };

  final PrinterDetails printer;
  final Filament filament;
  final PrintQuality quality;
  final SlicerDefaults defaults;

  /// As in `SlicerChoice`.
  final Map<String, Object> changed;

  /// Set by hand too, but the slicer it was last set up for does not have them. An older app passes over this.
  final Map<String, Object> elsewhere;
  final int rung;
  final String matters;

  Map<String, dynamic> toJson() => {
        'printer': printer.toJson(),
        'filament': filament.toJson(),
        'quality': quality.toJson(),
        'defaults': defaults.toJson(),
        'changed': changed,
        if (elsewhere.isNotEmpty) 'elsewhere': elsewhere,
        'rung': rung,
        'matters': matters,
      };
}

class SavedPrint {
  const SavedPrint({required this.id, this.name, required this.title, required this.changed, required this.setup, required this.models, required this.plates, this.shown = 0, this.bytes = 0});

  /// Throws when anything in it is not as this app writes it.
  factory SavedPrint.fromJson(String id, Map<String, dynamic> json, {int bytes = 0}) {
    if (json['version'] != kPrintVersion) throw FormatException('version ${json['version']}');
    final models = [
      for (final m in (json['models'] as List).cast<Map<String, dynamic>>())
        (file: _fileName(m['file'] as String), name: m['name'] as String, unit: ModelUnit.values.byName(m['unit'] as String)),
    ];
    final plates = [
      for (final plate in json['plates'] as List) [for (final part in (plate as List).cast<Map<String, dynamic>>()) _part(part, models.length)],
    ];
    if (plates.every((plate) => plate.isEmpty)) throw const FormatException('no parts');
    return SavedPrint(
      id: id,
      name: json['name'] as String?,
      title: json['title'] as String,
      changed: DateTime.fromMillisecondsSinceEpoch(json['changed'] as int),
      setup: SavedSetup.fromJson(json['setup'] as Map<String, dynamic>),
      models: models,
      plates: plates,
      shown: ((json['shown'] as num?) ?? 0).toInt().clamp(0, plates.length - 1),
      bytes: bytes,
    );
  }

  final String id;

  /// What the user called it. [title] is its first part's name.
  final String? name;
  final String title;
  final DateTime changed;
  final SavedSetup setup;
  final List<SavedModel> models;
  final List<List<SavedPart>> plates;

  /// Which plate was on the screen.
  final int shown;

  /// Its size on the disk.
  final int bytes;

  String get label => name ?? title;
  int get parts => plates.fold(0, (sum, plate) => sum + plate.length);

  SavedPrint renamed(String? name) => SavedPrint(id: id, name: name, title: title, changed: changed, setup: setup, models: models, plates: plates, shown: shown, bytes: bytes);

  Map<String, dynamic> toJson() => {
        'version': kPrintVersion,
        'name': name,
        'title': title,
        'changed': changed.millisecondsSinceEpoch,
        'setup': setup.toJson(),
        'shown': shown,
        'models': [for (final m in models) {'file': m.file, 'name': m.name, 'unit': m.unit.name}],
        'plates': [for (final plate in plates) [for (final p in plate) _partJson(p)]],
      };
}

final RegExp _modelFile = RegExp(r'^part-[0-9a-z-]+\.stl$');

/// Only ever a file in the print's own folder.
String _fileName(String name) => _modelFile.hasMatch(name) ? name : throw FormatException('not a model file: $name');

double _number(Object? value, {double low = -1e6, double high = 1e6}) {
  final n = (value as num).toDouble();
  return n >= low && n <= high ? n : throw FormatException('out of range: $n');
}

Turn3 _turn(Object? value) {
  final t = [for (final v in value as List) _number(v, low: -1.001, high: 1.001)];
  if (t.length != 9) throw const FormatException('not a rotation');
  double dot(int a, int b) => t[a] * t[b] + t[a + 1] * t[b + 1] + t[a + 2] * t[b + 2];
  final square = [for (final a in const [0, 3, 6]) dot(a, a) - 1, dot(0, 3), dot(0, 6), dot(3, 6)];
  final hand = t[0] * (t[4] * t[8] - t[5] * t[7]) - t[1] * (t[3] * t[8] - t[5] * t[6]) + t[2] * (t[3] * t[7] - t[4] * t[6]);
  if (square.any((v) => v.abs() > 1e-3) || hand < 0) throw const FormatException('not a rotation');
  return t;
}

SavedPart _part(Map<String, dynamic> json, int models) {
  final model = json['model'] as int, source = json['source'] as Map<String, dynamic>?, joined = json['joined'] as Map<String, dynamic>?;
  if (model < 0 || model >= models) throw const FormatException('no such model');
  return (
    model: model,
    name: json['name'] as String,
    link: json['link'] as int,
    kept: json['kept'] == true,
    tilt: _turn(json['tilt']),
    scale: _number(json['scale'], low: 1e-6, high: 100.01),
    mirrored: json['mirrored'] == true,
    turn: _number(json['turn']),
    x: _number(json['x']),
    y: _number(json['y']),
    source: joined != null
        ? JoinedLink(design: joined['design'] as String, file: joined['file'] as String?, of: [for (final one in joined['of'] as List) _joinedBody(one as Map<String, dynamic>)])
        : source == null
            ? null
            : DesignLink(design: source['design'] as String, file: source['file'] as String?, body: _body(source), fingerprint: source['fingerprint'] as String, turn: _turn(source['turn'])),
  );
}

BodyRef _body(Map<String, dynamic> json) => BodyRef([for (final step in json['path'] as List) step as String], json['body'] as String);

JoinedBody _joinedBody(Map<String, dynamic> json) {
  final matrix = [for (final v in json['matrix'] as List) _number(v)];
  if (matrix.length != 12) throw const FormatException('not a place');
  final one = JoinedBody(body: _body(json), name: json['name'] as String, fingerprint: json['fingerprint'] as String, matrix: matrix);
  _turn(one.turn);
  return one;
}

/// An object of several bodies has a word of its own, `joined`. An app from before them passes over it, and has the object as a part that
/// came from no design: whole, where it stood, and without Update.
Map<String, dynamic> _sourceJson(DesignSource source) {
  final from = {'design': source.design, if (source.file case final file?) 'file': file};
  Map<String, dynamic> body(BodyRef ref, String fingerprint) => {'path': ref.path, 'body': ref.bodyId, 'fingerprint': fingerprint};
  return switch (source) {
    DesignLink() => {'source': {...from, ...body(source.body, source.fingerprint), 'turn': source.turn}},
    JoinedLink() => {
        'joined': {
          ...from,
          'of': [for (final one in source.of) {...body(one.body, one.fingerprint), 'name': one.name, 'matrix': one.matrix}],
        },
      },
  };
}

Map<String, dynamic> _partJson(SavedPart p) => {
      'model': p.model,
      'name': p.name,
      'link': p.link,
      if (p.kept) 'kept': true,
      'tilt': p.tilt,
      'scale': p.scale,
      if (p.mirrored) 'mirrored': true,
      'turn': p.turn,
      'x': p.x,
      'y': p.y,
      if (p.source case final source?) ..._sourceJson(source),
    };

/// What is on the disk. [unreadable] is how many are not among [prints], from a newer app or damaged, and [unreadableBytes] what they take.
typedef SavedPrints = ({List<SavedPrint> prints, int unreadable, int unreadableBytes});

class PrintStore {
  PrintStore({Future<Directory> Function()? folder}) : _where = folder ?? _ownFolder;

  /// The app's own. One for all, since what a closed screen is still writing must be there when the next one reads.
  static final PrintStore shared = PrintStore();

  static Future<Directory> _ownFolder() async => Directory('${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}slicer-prints');

  final Future<Directory> Function() _where;
  Future<void> _last = Future.value();

  static final math.Random _random = math.Random.secure();
  static final RegExp _id = RegExp(r'^p[0-9a-z]+$');

  static String newId() => 'p${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}${_random.nextInt(1 << 30).toRadixString(36)}';

  /// One thing at a time, in the order asked.
  Future<T> _inTurn<T>(Future<T> Function() work) {
    final done = _last.then((_) => work());
    _last = done.then((_) {}, onError: (_) {});
    return done;
  }

  /// Everything asked for so far has been done.
  Future<void> settled() => _last;

  Future<Directory> _folderOf(String id) async {
    if (!_id.hasMatch(id)) throw ArgumentError.value(id);
    return Directory('${(await _where()).path}${Platform.pathSeparator}$id');
  }

  /// Where the models of [id] go, made if need be.
  Future<Directory> folderFor(String id) async => (await _folderOf(id)).create(recursive: true);

  File _json(Directory folder) => File('${folder.path}${Platform.pathSeparator}print.json');

  /// [models]: where each of [SavedPrint.models] is now. One that is elsewhere is copied in. [drop] are files that nothing needs any more
  /// once this is written.
  Future<void> save(SavedPrint print, {required List<File> models, Iterable<File> drop = const []}) => _inTurn(() async {
        final folder = await folderFor(print.id);
        for (final (i, model) in print.models.indexed) {
          final to = File('${folder.path}${Platform.pathSeparator}${model.file}');
          if (to.path == models[i].path || await to.exists()) continue;
          await (await models[i].copy('${to.path}.new')).rename(to.path);
        }
        await _write(folder, print);
        final used = {for (final m in print.models) m.file};
        for (final file in drop) {
          if (!used.contains(_nameOf(file))) await _delete(file);
        }
        // Only a new print or another model takes more room.
        final holds = '${print.id} $used';
        if (holds == _tidied) return;
        await _tidy(keep: print.id);
        _tidied = holds;
      });

  String? _tidied;

  Future<void> _write(Directory folder, SavedPrint print) async {
    final next = File('${_json(folder).path}.new');
    await next.writeAsString(jsonEncode(print.toJson()), flush: true);
    await next.rename(_json(folder).path);
  }

  static String _nameOf(FileSystemEntity entity) => entity.path.split(Platform.pathSeparator).last;

  static Future<void> _delete(FileSystemEntity entity) async {
    try {
      await entity.delete(recursive: entity is Directory);
    } on FileSystemException {
      // Gone already, or in use: it goes another time.
    }
  }

  /// Files of [id] that were never part of a saved plate. Its folder goes too when it holds none.
  Future<void> forget(String id, Iterable<File> files) => _inTurn(() async {
        for (final file in files) {
          await _delete(file);
        }
        final folder = await _folderOf(id);
        if (await folder.exists() && !await _json(folder).exists()) await _delete(folder);
      });

  /// The print, and its models' files, or null when it cannot be read. What a killed app left beside them is cleared away.
  Future<(SavedPrint, List<File>)?> open(String id) => _inTurn(() async {
        final folder = await _folderOf(id);
        final print = await _read(folder);
        if (print == null) return null;
        final used = {for (final m in print.models) m.file, 'print.json'};
        await for (final entity in folder.list()) {
          if (entity is File && !used.contains(_nameOf(entity))) await _delete(entity);
        }
        return (print, [for (final m in print.models) File('${folder.path}${Platform.pathSeparator}${m.file}')]);
      });

  Future<SavedPrint?> _read(Directory folder) async {
    try {
      final json = jsonDecode(await _json(folder).readAsString()) as Map<String, dynamic>;
      return SavedPrint.fromJson(_nameOf(folder), json, bytes: await _bytesIn(folder));
    } catch (_) {
      // Whatever is wrong with it, it is not worth stopping for: a TypeError as much as a FormatException.
      return null;
    }
  }

  static Future<int> _bytesIn(Directory folder) async {
    var sum = 0;
    await for (final entity in folder.list()) {
      if (entity is File) sum += await entity.length();
    }
    return sum;
  }

  Future<List<Directory>> _folders() async {
    final all = await _where();
    if (!await all.exists()) return const [];
    return [await for (final entity in all.list()) if (entity is Directory && _id.hasMatch(_nameOf(entity))) entity];
  }

  /// The last changed first.
  Future<SavedPrints> all() => _inTurn(_all);

  Future<SavedPrints> _all() async {
    final prints = <SavedPrint>[];
    var unreadable = 0, unreadableBytes = 0;
    for (final folder in await _folders()) {
      if (await _read(folder) case final print?) {
        prints.add(print);
      } else if (await _json(folder).exists()) {
        unreadable++;
        unreadableBytes += await _bytesIn(folder);
      }
    }
    prints.sort((a, b) => b.changed.compareTo(a.changed));
    return (prints: prints, unreadable: unreadable, unreadableBytes: unreadableBytes);
  }

  Future<void> rename(String id, String? name) => _inTurn(() async {
        final folder = await _folderOf(id);
        if (await _read(folder) case final print?) await _write(folder, print.renamed(name));
      });

  Future<void> delete(String id) => _inTurn(() async => _delete(await _folderOf(id)));

  /// Every one but [keep]; also those this app cannot read.
  Future<void> deleteAll({Set<String> keep = const {}}) => _inTurn(() async {
        for (final folder in await _folders()) {
          if (!keep.contains(_nameOf(folder))) await _delete(folder);
        }
      });

  /// Keeps to the limits. What it cannot read it leaves alone: a newer app may.
  Future<void> _tidy({required String keep}) async {
    var count = 1, bytes = 0;
    for (final print in (await _all()).prints) {
      if (print.id == keep) continue;
      count++;
      bytes += print.bytes;
      if (count > kMostPrints || bytes > kMostPrintBytes) await _delete(await _folderOf(print.id));
    }
    for (final folder in await _folders()) {
      // Never finished, and not by a screen that is open now.
      if (!await _json(folder).exists() && DateTime.now().difference((await folder.stat()).modified) > const Duration(days: 1)) await _delete(folder);
    }
  }
}
