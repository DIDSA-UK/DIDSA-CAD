import 'package:didsa_cad_client/assembly/save_copies.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('copyRelativePath keeps the folder and wraps the base name', () {
    expect(copyRelativePath('parts/Bracket.didsa', prefix: 'P1-', suffix: '-A'), 'parts/P1-Bracket-A.didsa');
    expect(copyRelativePath('Bracket.DIDSAprt', suffix: ' -b '), 'Bracket-b.didsa');
    expect(copyRelativePath(null, prefix: 'X-', fallbackName: 'Plate'), 'X-Plate.didsa');
  });

  test('childrenFirstPartIds writes referenced Parts before the Parts that place them, and survives a cycle', () {
    expect(childrenFirstPartIds({'root': ['a', 'b'], 'a': ['b'], 'b': []}, 'root'), ['b', 'a', 'root']);
    expect(childrenFirstPartIds({'root': ['a'], 'a': ['root']}, 'root'), ['a', 'root']);
  });

  test('automaticCopyPaths never takes a name an original or another copy has', () {
    final paths = automaticCopyPaths(
      rootPartId: 'r',
      rootNewPath: 'Copy.didsa',
      originalPathByPartId: {'r': 'Frame.didsa', 'a': 'Bracket.didsa', 'b': null},
      partNameById: {'b': 'Plate'},
      existingFiles: ['Frame.didsa', 'Bracket.didsa'],
      sameFolder: true,
    );
    expect(paths, {'r': 'Copy.didsa', 'a': 'Bracket_copy.didsa', 'b': 'Plate.didsa'});
    final elsewhere = automaticCopyPaths(
      rootPartId: 'r',
      rootNewPath: 'Copy.didsa',
      originalPathByPartId: {'r': 'Frame.didsa', 'a': 'Bracket.didsa'},
      partNameById: {},
      existingFiles: ['bracket.DIDSAprt', 'Bracket_copy.didsa'],
      sameFolder: false,
    );
    expect(elsewhere['a'], 'Bracket_copy2.didsa');
  });

  test('a Part with no file is copied under its name as one segment, inside the folder', () {
    expect(copyRelativePath(null, fallbackName: '../../Bracket'), '-..-Bracket.didsa');
    expect(copyRelativePath('sub/Gear.didsa', prefix: 'a/'), 'sub/a-Gear.didsa');
  });
}

