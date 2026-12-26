import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/viewport3d/extrude_errors.dart';

/// Every refusal in the "Errors" table of `docs/extrude-worker-briefs.md` reaches the user in words.
void main() {
  String? said(Map<String, dynamic> detail) =>
      extrudeRefusalMessage(ApiException('$detail', statusCode: 422, detail: detail));

  test('each type and reason has words of its own, with no code in them', () {
    final refusals = [
      for (final type in ['thin_extrude_failed', 'thin_sweep_failed'])
        for (final reason in ['too_thick', 'overlaps', 'other']) {'type': type, 'reason': reason},
      {'type': 'direction_in_sketch_plane'},
      for (final other in ['direction', 'through_all', 'up_to_face', 'thickness']) {'type': 'draft_not_supported', 'with': other},
      {'type': 'through_all_needs_cut'},
      for (final reason in ['missing', 'not_wanted', 'both_sides', 'depends_on_this_feature'])
        {'type': 'invalid_end', 'reason': reason},
      {'type': 'invalid_direction_ref', 'reason': 'depends_on_this_feature'},
      for (final field in ['end_ref', 'direction_ref']) {'type': 'reference_not_upstream', 'field': field},
      {'type': 'invalid_axis_ref', 'reason': 'axis_not_in_sketch_plane'},
      {'type': 'non_linear_edge'},
      {'type': 'up_to_face_misses'},
    ];
    for (final detail in refusals) {
      final words = said(detail);
      expect(words, isNotNull, reason: '$detail');
      expect(words, isNot(contains('_')), reason: '$detail');
      expect(words, endsWith('.'), reason: '$detail');
    }
  });

  test('anything else keeps its own message', () async {
    expect(said({'type': 'missing_body'}), isNull);
    expect(extrudeRefusalMessage(ApiException('No connection')), isNull);
    final other = ApiException('Boom', statusCode: 500);
    await expectLater(withPlainExtrudeRefusals(() async => throw other), throwsA(same(other)));
  });

  test('the request comes back with the words and the same status', () async {
    final refused = ApiException('{...}', statusCode: 422, detail: const {'type': 'up_to_face_misses'});
    await expectLater(
      withPlainExtrudeRefusals(() async => throw refused),
      throwsA(isA<ApiException>()
          .having((e) => e.message, 'message', startsWith('That face does not cover'))
          .having((e) => e.statusCode, 'statusCode', 422)),
    );
  });
}
