import 'dart:convert';

import 'package:csv/csv.dart';
import 'package:vector_math/vector_math_64.dart';

import 'geometry.dart' show axisNames;

/// As many as a sketch can have lines.
const int mostCsvPoints = 1000;

/// As far out as the server takes a point.
const double _largestMm = 1e7;

/// Why a file of points can not be used, in words for the user.
class PointsCsvException implements Exception {
  const PointsCsvException(this.message);
  final String message;
  @override
  String toString() => message;
}

const Map<String, double> _units = {'mm': 1, 'cm': 10, 'm': 1000, 'in': 25.4, 'ft': 304.8};

double? _number(String cell, bool decimalComma) {
  final value = double.tryParse(decimalComma ? cell.replaceAll(',', '.') : cell);
  return value == null || !value.isFinite ? null : value;
}

/// The points in a CSV file, in mm and in its order: X, Y and Z between commas, semicolons, tabs or spaces, one point on a line. A heading line can
/// name the columns, in any order and beside others, with a unit: `Z (m)`. Without one there are three columns, in mm. Lines that are empty or
/// start with # are left out. Any other line that is no point refuses the whole file: a point that is missing would not be seen.
List<Vector3> pointsFromCsv(List<int> bytes) {
  final String text;
  try {
    text = utf8.decode(bytes).replaceFirst('\uFEFF', '');
  } on FormatException {
    throw const PointsCsvException('This is not a text file. Save it as CSV (UTF-8) and try again');
  }
  final rows = [
    for (final (i, line) in const LineSplitter().convert(text).indexed)
      if (line.trim().isNotEmpty && !line.trim().startsWith('#')) (i + 1, line.trim()),
  ];
  if (rows.isEmpty) throw const PointsCsvException('There are no points in this file');

  final first = rows.first.$2;
  final between = [';', '\t', ','].where(first.contains).firstOrNull;
  List<String> cells(String line) => between == null
      ? line.split(RegExp(r'\s+'))
      : [for (final c in CsvToListConverter(fieldDelimiter: between, eol: '\n', shouldParseNumbers: false).convert(line).first) c.toString().trim()];

  var columns = [0, 1, 2], scales = [1.0, 1.0, 1.0], heading = false;
  final names = [for (final c in cells(first)) RegExp(r'^([xyz])\s*(?:[(\[_ ]\s*([a-z]+)\s*[)\]]?)?$').firstMatch(c.toLowerCase())];
  if (names.any((n) => n != null)) {
    heading = true;
    for (var k = 0; k < 3; k++) {
      final name = axisNames[k], at = names.indexWhere((n) => n?.group(1) == name.toLowerCase());
      if (at < 0) throw PointsCsvException('The heading has no column $name');
      final unit = names[at]!.group(2) ?? 'mm', scale = _units[unit];
      if (scale == null) throw PointsCsvException('The heading has a unit that is not known here: $unit. Use mm, cm, m, in or ft');
      columns[k] = at;
      scales[k] = scale;
    }
  }

  final points = <Vector3>[];
  for (final (number, line) in rows.skip(heading ? 1 : 0)) {
    final row = cells(line);
    while (row.length > 3 && row.last.isEmpty) {
      row.removeLast();
    }
    if (!heading && row.length > 3) throw const PointsCsvException('There are more than three columns. Add a first line that says which are X, Y and Z');
    final at = Vector3.zero();
    for (var k = 0; k < 3; k++) {
      final cell = columns[k] < row.length ? row[columns[k]] : '', value = _number(cell, between != ',');
      if (value == null) throw PointsCsvException('Line $number: ${cell.isEmpty ? 'there is no ${axisNames[k]}' : '"$cell" is not a number'}');
      at[k] = value * scales[k];
      if (at[k].abs() > _largestMm) throw PointsCsvException('Line $number: that is further out than 10 km');
    }
    points.add(at);
    if (points.length > mostCsvPoints) throw const PointsCsvException('There are more than 1,000 points in this file');
  }
  if (points.isEmpty) throw const PointsCsvException('There are no points in this file');
  return points;
}

/// [points] of a program in which Z is up, turned so that they stand upright here, where Y is.
List<Vector3> fromZUp(List<Vector3> points) => [for (final p in points) Vector3(p.x, p.z, p.y == 0 ? 0 : -p.y)];
