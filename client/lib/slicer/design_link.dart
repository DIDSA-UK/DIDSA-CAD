/// Where a part on the plate came from in 3D modelling, so that it can be swapped when the design changes.
library;

import 'dart:math' as math;

import '../config.dart';
import 'part_placement.dart' show Turn3, kUpright;

/// The design open in 3D modelling just now. Its [token] is made anew each time a design is opened: a copy of a file has the same ids in it
/// as the file, and must never be taken for it.
class OpenDesign {
  OpenDesign(this.partId, {String? sessionId, this.name = ''})
      : sessionId = sessionId ?? ApiConfig.sessionId,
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
  const DesignLink({required this.design, required this.body, required this.fingerprint, this.turn = kUpright});

  /// [OpenDesign.token].
  final String design;
  final BodyRef body;

  /// The server's name for the shape. It does not change when the body is only moved.
  final String fingerprint;

  /// How the assembly had it turned: the model on the plate is turned that way already.
  final Turn3 turn;
}
