/// How the slicer writes times, lengths, costs and file names. No widgets.
library;

/// "2 h 40", "45 min", "3 d 4 h". Under a minute counts as one.
String formatPrintTime(double seconds) {
  final minutes = (seconds / 60).round();
  if (minutes < 1) return '1 min';
  if (minutes < 60) return '$minutes min';
  final hours = minutes ~/ 60;
  if (hours < 48) return minutes % 60 == 0 ? '$hours h' : '$hours h ${(minutes % 60).toString().padLeft(2, '0')}';
  return hours % 24 == 0 ? '${hours ~/ 24} d' : '${hours ~/ 24} d ${hours % 24} h';
}

const _days = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// When a print started at [now] ends: "19:20", "07:05 tomorrow", "07:05 on Friday", "07:05 on 14 Jan".
String formatFinish(double seconds, DateTime now) {
  final end = now.add(Duration(seconds: seconds.round()));
  final time = '${end.hour.toString().padLeft(2, '0')}:${end.minute.toString().padLeft(2, '0')}';
  // Whole calendar days apart, counted in UTC so that a change of the clocks does not make a day 23 hours long.
  final days = DateTime.utc(end.year, end.month, end.day).difference(DateTime.utc(now.year, now.month, now.day)).inDays;
  return switch (days) {
    0 => time,
    1 => '$time tomorrow',
    < 7 => '$time on ${_days[end.weekday - 1]}',
    _ => '$time on ${end.day} ${_months[end.month - 1]}',
  };
}

/// A number without needless zeros: 0.2, 15, 1.28.
String formatNumber(num value, {int decimals = 2}) {
  // 1.275 is stored as a little less, and would be written 1.27.
  final text = (value + value.sign * 1e-9).toStringAsFixed(decimals);
  final short = text.contains('.') ? text.replaceFirst(RegExp(r'\.?0+$'), '') : text;
  return short == '-0' ? '0' : short;
}

String formatGrams(double grams) => '${formatNumber(grams, decimals: grams < 100 ? 1 : 0)} g';

/// What the filament of a print costs. [currency] is whatever the user typed: a sign goes in front, letters go behind.
String formatCost(double grams, double pricePerKg, String currency) {
  final amount = (grams / 1000 * pricePerKg).toStringAsFixed(2);
  if (currency.isEmpty) return amount;
  return RegExp(r'[A-Za-z]$').hasMatch(currency) ? '$amount $currency' : '$currency$amount';
}

/// Reads a number typed with a dot or a comma. Null when it is not one.
double? parseNumber(String text) {
  final value = double.tryParse(text.trim().replaceAll(',', '.'));
  return value != null && value.isFinite ? value : null;
}

/// The thickness of [walls] lines side by side.
double wallsToMm(int walls, double lineMm) => walls * lineMm;

/// The number of lines nearest to a thickness, from 1 to 10.
int mmToWalls(double mm, double lineMm) => (mm / lineMm).round().clamp(1, 10);

/// The longest name [gcodeFileName] gives, without its ending. Some printers show only the first twenty or so letters.
const int kMaxGcodeName = 20;

/// A name a printer's card can take: letters, digits and dashes, short, ending `.gcode`. [plate] is there when there are several.
String gcodeFileName(String partName, {int? plate}) {
  final dot = partName.lastIndexOf('.');
  final base = dot > 0 ? partName.substring(0, dot) : partName;
  var name = base.replaceAll(RegExp(r'[^A-Za-z0-9]+'), '-');
  final ending = plate == null ? '' : '-plate-$plate', most = kMaxGcodeName - ending.length;
  if (name.length > most) name = name.substring(0, most);
  name = name.replaceAll(RegExp(r'^-+|-+$'), '');
  return '${name.isEmpty ? 'part' : name}$ending.gcode';
}

/// A printer's name as shown: the nozzle size has its own place.
String printerDisplayName(String name) => name.replaceFirst(RegExp(r'\s*\(?\d+(\.\d+)?\s*(mm)?\s*nozzle\)?\s*$', caseSensitive: false), '');

/// "12 MB", "340 KB".
String formatBytes(int bytes) {
  const mega = 1024 * 1024;
  if (bytes >= mega) return '${formatNumber(bytes / mega, decimals: bytes < 10 * mega ? 1 : 0)} MB';
  return '${(bytes / 1024).ceil()} KB';
}

/// "today 14:05", "3 Dec", "3 Dec 2025".
String formatDay(DateTime then, DateTime now) {
  if (then.year != now.year) return '${then.day} ${_months[then.month - 1]} ${then.year}';
  if (then.month != now.month || then.day != now.day) return '${then.day} ${_months[then.month - 1]}';
  return 'today ${then.hour.toString().padLeft(2, '0')}:${then.minute.toString().padLeft(2, '0')}';
}
