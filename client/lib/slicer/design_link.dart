/// Where a part on the plate came from in 3D modelling, so that it can be swapped when the design changes.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import '../config.dart';
import 'part_placement.dart' show Turn3, kUpright;

/// The design open in 3D modelling just now. Its [token] is made anew each time a design is opened: a copy of a file has the same ids in it
/// as the file, and must never be taken for it. Closed and opened again, it is known by where it is saved ([file]).
class OpenDesign {
  OpenDesign(this.partId, {String? sessionId, this.name = '', String? Function()? savedAs})
      : _savedAs = savedAs ?? _nowhere,
        sessionId = sessionId ?? ApiConfig.sessionId,
        token = [for (var i = 0; i < 4; i++) _random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0')].join();

  static final math.Random _random = math.Random.secure();

  /// The one whose screen is open, if any: at most one, since the server holds one for each app.
  static OpenDesign? current;

  final String token;

  /// The part or assembly it is all in.
  final String partId;

  /// The `X-Document-Session` it is open in. Never saved: whoever has it can change the design.
  final String sessionId;
  final String name;

  /// Where it is saved just now, which Save As changes, or null.
  final String? Function() _savedAs;
  static String? _nowhere() => null;

  /// The same each time this design is opened from the same place, and never for a copy of it somewhere else. Null when it is not saved, or
  /// the device does not say where. A hash, since a saved print must not tell a server's address or where the user keeps their files.
  String? get file {
    final at = _savedAs();
    return at == null ? null : sha256.convert(utf8.encode('$partId\n$at')).toString().substring(0, 32);
  }

  /// Whether a part came from this design.
  bool made(DesignLink? part) => part != null && (part.design == token || (part.file != null && part.file == file));
}

/// One body of a design, as the server names it: where its component stands in the assembly, and the body in that.
class BodyRef {
  BodyRef(List<String> path, this.bodyId) : path = List.unmodifiable(path);

  final List<String> path;
  final String bodyId;

  String get _key => '${path.join('/')}|$bodyId';

  Map<String, dynamic> toJson() => {'occurrence_path': path, 'body_id': bodyId};

  @override
  bool operator ==(Object other) => other is BodyRef && other._key == _key;

  @override
  int get hashCode => _key.hashCode;

  @override
  String toString() => _key;
}

/// Which body of which design a part is, and the shape it had then.
class DesignLink {
  const DesignLink({required this.design, required this.body, required this.fingerprint, this.turn = kUpright, this.file});

  /// [OpenDesign.token].
  final String design;

  /// [OpenDesign.file], as it was when the part was sent.
  final String? file;
  final BodyRef body;

  /// The server's name for the shape. It does not change when the body is only moved.
  final String fingerprint;

  /// How the assembly had it turned: the model on the plate is turned that way already.
  final Turn3 turn;
}
