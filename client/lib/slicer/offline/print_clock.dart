/// How long the printer takes, worked out as its own planner does: it speeds up, slows down for corners, and never quite reaches the speed
/// asked for on a short line. The engine's own estimate leaves that out and makes up for it with a guess.
library;

import 'dart:math' as math;

/// How fast the Ender goes round a corner without slowing down, each way: Marlin's "jerk".
const double _jerk = 8;

/// Warming up, homing and measuring the plate.
const double kGettingReadyS = 240;

class PrintClock {
  PrintClock(this.acceleration);

  double acceleration;

  /// The moves since it last stood still. Long enough runs are settled in parts.
  final List<_Leg> _legs = [];
  double _seconds = kGettingReadyS;
  double _entry = 0;

  static const int _most = 256;

  void move(double dx, double dy, double mmS) {
    final length = math.sqrt(dx * dx + dy * dy);
    if (length < 1e-6) return;
    final leg = _Leg(length, dx / length, dy / length, mmS, acceleration);
    if (_legs.isNotEmpty) {
      final last = _legs.last;
      // Each axis may jump by [_jerk]. At top speed this corner would make them jump by so much.
      final speed = math.min(last.speed, leg.speed);
      final jump = math.max((leg.ux - last.ux).abs(), (leg.uy - last.uy).abs()) * speed;
      leg.corner = jump <= _jerk ? speed : speed * _jerk / jump;
    }
    _legs.add(leg);
    if (_legs.length >= 2 * _most) _settle(_most);
  }

  /// Something the head stands still for.
  void pause(double seconds) {
    _settle(_legs.length);
    _entry = 0;
    _seconds += seconds;
  }

  double finish() {
    _settle(_legs.length);
    return _seconds;
  }

  /// Counts the first [count] moves, knowing those after them.
  void _settle(int count) {
    if (count == 0) return;
    // From the end back: how fast may each begin, to be slow enough for what follows.
    var after = 0.0;
    final begin = List<double>.filled(_legs.length, 0);
    for (var i = _legs.length - 1; i >= 0; i--) {
      final leg = _legs[i];
      final corner = i == 0 ? _entry : leg.corner;
      begin[i] = after = math.min(corner, math.sqrt(after * after + 2 * leg.acceleration * leg.length));
    }
    var speed = math.min(_entry, begin[0]);
    for (var i = 0; i < count; i++) {
      final leg = _legs[i], a = leg.acceleration;
      final end = math.min(i + 1 < _legs.length ? begin[i + 1] : 0.0, math.sqrt(speed * speed + 2 * a * leg.length));
      final top = math.min(leg.speed, math.sqrt((2 * a * leg.length + speed * speed + end * end) / 2));
      final ramps = (2 * top * top - speed * speed - end * end) / (2 * a);
      _seconds += (2 * top - speed - end) / a + math.max(0, leg.length - ramps) / top;
      speed = end;
    }
    _entry = speed;
    _legs.removeRange(0, count);
  }
}

class _Leg {
  _Leg(this.length, this.ux, this.uy, this.speed, this.acceleration);

  final double length, ux, uy, speed, acceleration;
  double corner = 0;
}
