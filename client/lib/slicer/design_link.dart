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
  bool made(DesignSource? part) => part != null && (part.design == token || (part.file != null && part.file == file));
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

/// How a part stands to the design it was sent from: as it is there, changed since, or no longer there.
enum DesignNews { none, newer, gone }

/// A body as it is in the design just now. [fingerprint] is the server's name for its shape: it does not change when the body is only moved.
/// [matrix]: where the assembly puts it, 12 numbers, the first three rows of a 4x4 matrix, row by row.
typedef BodyState = ({String fingerprint, List<double> matrix});

const List<double> kUnmoved = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0];

Turn3 _turnOf(List<double> matrix) => [for (final i in const [0, 1, 2, 4, 5, 6, 8, 9, 10]) matrix[i]];

/// Where a part on the plate came from.
sealed class DesignSource {
  const DesignSource({required this.design, this.file});

  /// [OpenDesign.token].
  final String design;

  /// [OpenDesign.file], as it was when the part was sent.
  final String? file;

  Iterable<BodyRef> get bodies;

  /// The same for parts that are the same bodies of the same design, whatever version of them each is.
  String get subject;

  /// The same for parts whose models are turned alike in their own numbers.
  String get standing;

  /// [now] has every one of [bodies], with null for one that has gone.
  DesignNews newsFrom(Map<BodyRef, BodyState?> now);
}

/// Which body of which design a part is, and the shape it had then.
class DesignLink extends DesignSource {
  const DesignLink({required super.design, required this.body, required this.fingerprint, this.turn = kUpright, super.file});

  final BodyRef body;

  /// [BodyState.fingerprint].
  final String fingerprint;

  /// How the assembly had it turned: the model on the plate is turned that way already.
  final Turn3 turn;

  @override
  Iterable<BodyRef> get bodies => [body];
  @override
  String get subject => '$body';
  @override
  String get standing => turn.join(',');

  /// Where it stands in the assembly does not matter: it stands on the plate by itself.
  @override
  DesignNews newsFrom(Map<BodyRef, BodyState?> now) => switch (now[body]) {
        null => DesignNews.gone,
        final BodyState body => body.fingerprint == fingerprint ? DesignNews.none : DesignNews.newer,
      };
}

/// One body of a [JoinedLink], and how it was when they were joined.
class JoinedBody {
  const JoinedBody({required this.body, required this.name, required this.fingerprint, this.matrix = kUnmoved});

  final BodyRef body;
  final String name;

  /// As in [BodyState].
  final String fingerprint;
  final List<double> matrix;

  Turn3 get turn => _turnOf(matrix);
}

/// Several bodies of a design that are one object on the plate, each where the assembly had it.
class JoinedLink extends DesignSource {
  JoinedLink({required super.design, required this.of, super.file});

  final List<JoinedBody> of;

  @override
  late final Iterable<BodyRef> bodies = [for (final one in of) one.body];
  @override
  late final String subject = 'joined ${([for (final one in of) '${one.body}']..sort()).join(' ')}';
  @override
  late final String standing = [for (final one in of) '${one.body} ${one.matrix.join(',')}'].join(' ');

  /// Those that are no longer in the design: Update leaves them out.
  List<String> goneFrom(Map<BodyRef, BodyState?> now) => [for (final one in of) if (now[one.body] == null) one.name];

  /// Newer also when some have gone, or when one has moved among the others. All of them moved as one is nothing new.
  @override
  DesignNews newsFrom(Map<BodyRef, BodyState?> now) {
    final left = [for (final one in of) if (now[one.body] case final state?) (one, state)];
    if (left.isEmpty) return DesignNews.gone;
    if (left.length < of.length || left.any((l) => l.$1.fingerprint != l.$2.fingerprint)) return DesignNews.newer;
    final (first, firstNow) = left.first;
    return left.skip(1).every((l) => _sameWithin(_seenFrom(first.matrix, l.$1.matrix), _seenFrom(firstNow.matrix, l.$2.matrix))) ? DesignNews.none : DesignNews.newer;
  }

  /// Where [b] is, seen from [a]. Neither is ever more than turned and moved.
  static List<double> _seenFrom(List<double> a, List<double> b) {
    final from = [b[3] - a[3], b[7] - a[7], b[11] - a[11]];
    return [
      for (var row = 0; row < 3; row++) ...[
        for (var col = 0; col < 3; col++) a[row] * b[col] + a[4 + row] * b[4 + col] + a[8 + row] * b[8 + col],
        a[row] * from[0] + a[4 + row] * from[1] + a[8 + row] * from[2],
      ],
    ];
  }

  /// Mates solved again put things back within far less than this. The server takes parts this near each other, 0.002 mm, for touching.
  static bool _sameWithin(List<double> a, List<double> b) {
    for (var i = 0; i < 12; i++) {
      if ((a[i] - b[i]).abs() > (i % 4 == 3 ? 0.002 : 1e-5)) return false;
    }
    return true;
  }
}

/// How the model of a part was turned in its own numbers, and how its newer one is: see `tiltAfter`. An object of several bodies is only taken
/// to be turned when all of them were turned alike. Otherwise something in it moved, and the object stands as the assembly does.
(Turn3, Turn3) turnedBetween(DesignSource before, DesignSource now) {
  switch ((before, now)) {
    case (final DesignLink a, final DesignLink b):
      return (a.turn, b.turn);
    case (final JoinedLink a, final JoinedLink b):
      final then = {for (final one in a.of) one.body: one};
      final pairs = [for (final one in b.of) if (then[one.body] case final old?) (old.turn, one.turn)];
      Turn3 by((Turn3, Turn3) p) => [for (var r = 0; r < 9; r += 3) for (var c = 0; c < 9; c += 3) p.$1[r] * p.$2[c] + p.$1[r + 1] * p.$2[c + 1] + p.$1[r + 2] * p.$2[c + 2]];
      if (pairs.isEmpty) break;
      final first = by(pairs.first);
      if (pairs.skip(1).every((p) => Iterable<int>.generate(9).every((i) => (by(p)[i] - first[i]).abs() < 1e-5))) return pairs.first;
    default:
  }
  return (kUpright, kUpright);
}
