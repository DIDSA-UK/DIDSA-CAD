import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/ai/ai_part_naming.dart';

/// Multi-part/assembly overhaul, Phase C
/// (`docs/ai-modelling/13-multi-part-assembly-overhaul.md`):
/// [nextAvailablePartName]'s own collision-avoidance logic.
void main() {
  test('with no existing files, returns sequence 1, zero-padded to 3 digits', () {
    expect(nextAvailablePartName(const [], typePrefix: 'PLATE'), 'PLATE_001');
  });

  test('skips past the highest existing sequence number for the same prefix', () {
    final existing = ['PLATE_001.DIDSAprt', 'PLATE_002.DIDSAprt', 'TUBE_001.DIDSAprt'];
    expect(nextAvailablePartName(existing, typePrefix: 'PLATE'), 'PLATE_003');
    expect(nextAvailablePartName(existing, typePrefix: 'TUBE'), 'TUBE_002');
  });

  test('a gap in the sequence is not reused - always the max + 1, never the lowest free slot', () {
    final existing = ['PLATE_001.DIDSAprt', 'PLATE_003.DIDSAprt'];
    expect(nextAvailablePartName(existing, typePrefix: 'PLATE'), 'PLATE_004');
  });

  test('prefix matching is case-insensitive', () {
    final existing = ['plate_005.DIDSAprt'];
    expect(nextAvailablePartName(existing, typePrefix: 'PLATE'), 'PLATE_006');
  });

  test('ignores files under a different prefix, files in subdirectories, and non-sequenced names', () {
    final existing = ['subdir/PLATE_002.DIDSAprt', 'notes.txt', 'MyPart.DIDSAprt', 'BRACKET_009.DIDSAprt'];
    expect(nextAvailablePartName(existing, typePrefix: 'PLATE'), 'PLATE_003');
  });

  test('sanitizes a loosely-formatted LLM-proposed prefix into a clean, conventional one', () {
    expect(nextAvailablePartName(const [], typePrefix: 'mounting plate'), 'MOUNTING_PLATE_001');
    expect(nextAvailablePartName(const [], typePrefix: '  shs-tube  '), 'SHS_TUBE_001');
  });

  test('padWidth is configurable', () {
    expect(nextAvailablePartName(const [], typePrefix: 'PLATE', padWidth: 4), 'PLATE_0001');
  });

  test('a double-digit-or-more existing sequence is still found correctly (no lexicographic-only comparison)', () {
    final existing = ['PLATE_009.DIDSAprt', 'PLATE_010.DIDSAprt'];
    expect(nextAvailablePartName(existing, typePrefix: 'PLATE'), 'PLATE_011');
  });

  group('file name prefix / suffix (bug report 2026-12-18, W3)', () {
    test('wraps the PREFIX_NNN name in the prefix and suffix', () {
      expect(
        nextAvailablePartName(const [], typePrefix: 'PLATE', fileNamePrefix: 'P1234-', fileNameSuffix: '-A'),
        'P1234-PLATE_001-A',
      );
    });

    test('counts only existing names with the same affixes', () {
      final existing = [
        'P1234-PLATE_001-A.didsa',
        'P1234-PLATE_002-A.didsa',
        'PLATE_009.didsa', // no affixes
        'P1234-PLATE_007-B.didsa', // other suffix
        'P9999-PLATE_008-A.didsa', // other prefix
      ];
      expect(
        nextAvailablePartName(existing, typePrefix: 'PLATE', fileNamePrefix: 'P1234-', fileNameSuffix: '-A'),
        'P1234-PLATE_003-A',
      );
    });

    test('affixed files do not advance a plain run, and a plain run does not advance an affixed one', () {
      final existing = ['P1234-PLATE_005-A.didsa', 'PLATE_002.didsa'];
      expect(nextAvailablePartName(existing, typePrefix: 'PLATE'), 'PLATE_003');
      expect(
        nextAvailablePartName(['PLATE_002.didsa'], typePrefix: 'PLATE', fileNamePrefix: 'P1-'),
        'P1-PLATE_001',
      );
    });

    test('prefix only and suffix only work, affixes match case-insensitively and are trimmed', () {
      expect(nextAvailablePartName(['p1-plate_004.didsa'], typePrefix: 'PLATE', fileNamePrefix: ' P1- '), 'P1-PLATE_005');
      expect(nextAvailablePartName(['PLATE_004-rev2.didsa'], typePrefix: 'PLATE', fileNameSuffix: '-REV2'), 'PLATE_005-REV2');
    });
  });
}
