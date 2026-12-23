/// Reads what an AI answered. No drawing, no network, no storage.
///
/// An answer is not to be trusted: it may be wrong, cut off, or written by somebody who means harm. What comes out of here is a list of names
/// with a number or a word each, and one line of plain text about why. Whether a name is known and its value allowed is decided by whoever
/// knows the printer ([checkAnswer]), then by the forms, and by the server. Anything else in it, and it is refused as a whole.
library;

import 'dart:convert';

import 'my_profiles.dart' show hiddenSigns;

/// What the AI is asked for.
enum AiJob {
  /// Other settings for what is on the plate.
  tune,

  /// A filament of the user's own.
  filament,

  /// A printer of the user's own.
  printer,
}

/// What makes an answer one of ours, and the version of its shape.
const String kAnswerMark = 'didsa_slicer_answer';
const int kAnswerVersion = 1;

/// A long one is a few thousand letters. Anything much larger is something else.
const int kMostAnswerLetters = 100 * 1024;
const int kMostChanges = 100;
const int _longestWhy = 300, _longestWord = 40;

/// [to] is a number or a word.
typedef AiChange = ({String name, Object to, String why});

class AiAnswer {
  const AiAnswer({required this.job, required this.about, required this.changes});

  final AiJob job;

  /// Which printer, and which filament, it says it is for.
  final ({String printer, String filament}) about;

  /// Each name once.
  final List<AiChange> changes;
}

/// Text out of an answer, to be shown: on one line, with nothing hidden in it, and not long.
String plainText(String text, {int most = _longestWhy}) {
  // Cut first: it may be very long.
  final some = text.length > most * 4 ? text.substring(0, most * 4) : text;
  final tidy = some.replaceAll(RegExp(r'\s+'), ' ').replaceAll(hiddenSigns, '').trim();
  if (tidy.length <= most) return tidy;
  // Not through the middle of a sign that takes two places.
  final end = (tidy.codeUnitAt(most - 1) & 0xFC00) == 0xD800 ? most - 1 : most;
  return '${tidy.substring(0, end)}…';
}

/// Finds the one answer in [text], which may have talk round it. Throws a [FormatException] that can be shown.
AiAnswer readAiAnswer(String text) {
  if (text.length > kMostAnswerLetters) throw const FormatException('This is far too long to be an answer.');
  final found = <String, Map<String, dynamic>>{};
  final said = '"$kAnswerMark"';
  var marks = 0;
  for (var at = text.indexOf(said); at >= 0; at = text.indexOf(said, at + said.length)) {
    if (++marks > 5) throw const FormatException('There is more than one answer in it. Take in only the last one.');
    if (_around(text, at) case (final written, final json)?) found[written] = json;
  }
  if (marks == 0) throw const FormatException("There is no answer for the slicer in it. It should be the AI's slicer_profile.json, or all of its reply.");
  if (found.isEmpty) throw const FormatException('The answer is not complete, or not written as it should be. Ask the AI to write it again.');
  if (found.length > 1) throw const FormatException('There is more than one answer in it. Take in only the last one.');
  return _read(found.values.single);
}

/// The object that has the mark at [at] among its own fields, as it is written and as it reads, or null when it cannot be read.
(String, Map<String, dynamic>)? _around(String text, int at) {
  var start = at;
  // The mark comes first, as it was asked for, or after what else it holds: a few braces further back at most.
  for (var tries = 0; tries < 200 && start > 0; tries++) {
    start = text.lastIndexOf('{', start - 1);
    if (start < 0) return null;
    final end = _endOf(text, start);
    if (end == null || end <= at) continue;
    final written = text.substring(start, end);
    try {
      if (jsonDecode(written) case final Map<String, dynamic> json when json.containsKey(kAnswerMark)) return (written, json);
    } on FormatException {
      // Perhaps one further out can.
    }
  }
  return null;
}

/// Just after the brace that closes the one at [start], or null when nothing does.
int? _endOf(String text, int start) {
  var depth = 0, quoted = false;
  for (var i = start; i < text.length; i++) {
    final sign = text.codeUnitAt(i);
    if (quoted) {
      if (sign == 0x5C) {
        i++;
      } else if (sign == 0x22) {
        quoted = false;
      }
    } else if (sign == 0x22) {
      quoted = true;
    } else if (sign == 0x7B) {
      depth++;
    } else if (sign == 0x7D && --depth == 0) {
      return i + 1;
    }
  }
  return null;
}

String _short(Object? text) => plainText('$text', most: 40);

void _only(Map<String, dynamic> json, Set<String> known) {
  for (final name in json.keys) {
    if (!known.contains(name)) throw FormatException('It has something in it that this app does not take: ${_short(name)}.');
  }
}

AiAnswer _read(Map<String, dynamic> json) {
  _only(json, const {kAnswerMark, 'task', 'for', 'changes'});
  if (json[kAnswerMark] != kAnswerVersion) throw const FormatException('The answer is for another version of the app. Share the request again, and use the answer to that.');
  final job = AiJob.values.where((job) => job.name == json['task']).firstOrNull;
  if (job == null) throw const FormatException('It does not say what it is an answer to.');
  final about = json['for'], list = json['changes'];
  if (about is! Map<String, dynamic>) throw const FormatException('It does not say which printer it is for.');
  _only(about, const {'printer', 'filament'});
  final printer = about['printer'], filament = about['filament'] ?? '';
  if (printer is! String || filament is! String) throw const FormatException('It does not say which printer it is for.');
  if (list is! List) throw const FormatException('It does not say what to change.');
  if (list.length > kMostChanges) throw const FormatException('It changes far more than there is to change.');
  final changes = <AiChange>[], names = <String>{};
  for (final one in list) {
    if (one is! Map<String, dynamic>) throw const FormatException('One of its changes cannot be read.');
    _only(one, const {'name', 'to', 'why'});
    final name = one['name'], to = one['to'], why = one['why'] ?? '';
    if (name is! String || why is! String) throw const FormatException('One of its changes cannot be read.');
    if (!names.add(name)) throw FormatException('It changes the same thing twice: ${_short(name)}.');
    final Object value = switch (to) {
      // What is used is what is shown: no more than three decimals.
      final num n when n.isFinite && n.abs() < 1e6 => _rounded(n),
      final String word when word.length <= _longestWord => word,
      _ => throw FormatException('What it wants for ${_short(name)} is neither a number nor one of the words.'),
    };
    changes.add((name: name, to: value, why: plainText(why)));
  }
  return AiAnswer(job: job, about: (printer: printer, filament: filament), changes: changes);
}

String _same(String name) => name.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

/// Refuses an answer to something else than was asked, or for another printer or filament than those chosen here. [refuse] says why one change
/// cannot be, or null, given all of them. Throws a [FormatException] with every reason, up to five.
void checkAnswer(AiAnswer answer, {required AiJob job, required String printer, required String filament, required Map<String, String?> Function(Map<String, Object> changes) refuse}) {
  if (answer.job != job) {
    throw FormatException(switch (answer.job) {
      AiJob.tune => 'This answer is about the settings of a print. Take it in under Ask an AI, below the settings.',
      AiJob.filament => 'This answer is about a new filament. Take it in under My filaments.',
      AiJob.printer => 'This answer is about a new printer. Take it in under My printers.',
    });
  }
  if (_same(answer.about.printer) != _same(printer)) {
    throw FormatException('This answer is for another printer: ${_short(answer.about.printer)}. Here it is ${plainText(printer, most: 80)}.');
  }
  if (job != AiJob.printer && _same(answer.about.filament) != _same(filament)) {
    throw FormatException('This answer is for another filament: ${_short(answer.about.filament)}. Here it is ${plainText(filament, most: 80)}.');
  }
  if (answer.changes.isEmpty) throw const FormatException('The AI would change nothing.');
  final refused = refuse({for (final change in answer.changes) change.name: change.to});
  final why = [
    for (final change in answer.changes)
      if (refused[change.name] case final reason?) '${_short(change.name)}, ${_short(change.to)}: $reason',
  ];
  if (why.isEmpty) return;
  throw FormatException(['The answer is not used, because of what it asks for:', ...why.take(5), if (why.length > 5) 'And ${why.length - 5} more.'].join('\n'));
}

num _rounded(num n) {
  final short = (n * 1000).round() / 1000;
  return short == short.roundToDouble() ? short.round() : short;
}
