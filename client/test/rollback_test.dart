import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/viewport3d/rollback.dart';

FeatureDto _feature(String id, {String type = 'sketch'}) =>
    FeatureDto(type: type, id: id, locked: false, produces: type == 'sketch' ? 'sketch' : 'body');

void main() {
  group('featureIdsAfter', () {
    test('returns every id after the named Feature, in order', () {
      final features = [_feature('a'), _feature('b'), _feature('c'), _feature('d')];

      expect(featureIdsAfter(features, 'b'), {'c', 'd'});
    });

    test('the last Feature has nothing after it - empty set', () {
      final features = [_feature('a'), _feature('b')];

      expect(featureIdsAfter(features, 'b'), isEmpty);
    });

    test('the first Feature returns every other Feature', () {
      final features = [_feature('a'), _feature('b'), _feature('c')];

      expect(featureIdsAfter(features, 'a'), {'b', 'c'});
    });

    test('an unknown Feature id returns an empty set rather than throwing', () {
      final features = [_feature('a'), _feature('b')];

      expect(featureIdsAfter(features, 'does-not-exist'), isEmpty);
    });

    test('a single-Feature Part always returns empty', () {
      expect(featureIdsAfter([_feature('only')], 'only'), isEmpty);
    });

    test('an empty Part returns empty for any id', () {
      expect(featureIdsAfter(const [], 'anything'), isEmpty);
    });
  });

  group('D6 (#17): the rollback bar helpers', () {
    final features = [_feature('a'), _feature('b'), _feature('c')];

    test('featureIdsFrom: the feature and everything after it; unknown is empty', () {
      expect(featureIdsFrom(features, 'b'), {'b', 'c'});
      expect(featureIdsFrom(features, 'a'), {'a', 'b', 'c'});
      expect(featureIdsFrom(features, 'zzz'), isEmpty);
    });

    test('firstRolledBackFeatureId: the first in build order, whatever the set\'s order; null when none', () {
      expect(firstRolledBackFeatureId(features, {'c', 'b'}), 'b');
      expect(firstRolledBackFeatureId(features, {'gone'}), isNull);
      expect(firstRolledBackFeatureId(features, {}), isNull);
    });
  });

  group('D6 (#17): InsertBeforeClient (spec section 13: insert_before)', () {
    ({InsertBeforeClient client, List<http.Request> seen}) make(String? Function(String) provider) {
      final seen = <http.Request>[];
      final client = InsertBeforeClient(MockClient((r) async {
        seen.add(r);
        return http.Response('{}', 200);
      }))
        ..provider = provider;
      return (client: client, seen: seen);
    }

    test('which routes take it', () {
      bool takes(String m, String path) => InsertBeforeClient.takesInsertBefore(m, path);
      expect(takes('POST', '/document/parts/p1/extrude-features'), isTrue);
      expect(takes('POST', '/document/parts/p1/features/sketch'), isTrue);
      expect(takes('POST', '/document/parts/p1/pattern-features/coarse-preview'), isTrue);
      expect(takes('POST', '/document/parts/p1/ai-plan/validate'), isTrue);
      expect(takes('DELETE', '/document/parts/p1/features/f1'), isTrue);
      // Not: the two gear job routes (they refuse it), the cascade delete (it reads the whole history), reads, edits, other POSTs.
      expect(takes('POST', '/document/parts/p1/bevel-pair-features/jobs'), isFalse);
      expect(takes('POST', '/document/parts/p1/planetary-gear-features/jobs'), isFalse);
      expect(takes('DELETE', '/document/parts/p1/features/f1/cascade'), isFalse);
      expect(takes('GET', '/document/parts/p1/features'), isFalse);
      expect(takes('PATCH', '/document/parts/p1/extrude-features/f1'), isFalse);
      expect(takes('POST', '/document/parts/p1/occurrences'), isFalse);
      expect(takes('POST', '/document/parts/p1/mesh'), isFalse);
      expect(takes('POST', '/document/new'), isFalse);
    });

    test('adds the parameter with the id the provider names for that part, and keeps method, body, headers and the other query', () async {
      final asked = <String>[];
      final t = make((partId) {
        asked.add(partId);
        return 'feature-9';
      });
      await t.client.post(Uri.parse('http://x/document/parts/p1/extrude-features?dry=1'), headers: {'X-Test': 'y', 'Content-Type': 'application/json'}, body: '{"a":1}');
      expect(asked, ['p1']);
      final r = t.seen.single;
      expect(r.method, 'POST');
      expect(r.url.queryParameters, {'dry': '1', 'insert_before': 'feature-9'});
      expect(r.body, '{"a":1}');
      expect(r.headers['X-Test'], 'y');
      await t.client.delete(Uri.parse('http://x/document/parts/p1/features/f1'));
      expect(t.seen.last.url.queryParameters, {'insert_before': 'feature-9'});
    });

    test('finds the part path behind a base-URL path prefix', () async {
      final t = make((_) => 'f7');
      await t.client.post(Uri.parse('https://host/cad/document/parts/p1/extrude-features'), body: '{}');
      expect(t.seen.single.url.queryParameters, {'insert_before': 'f7'});
      expect(InsertBeforeClient.takesInsertBefore('POST', '/cad/document/parts/p1/extrude-features'), isTrue);
    });

    test('adds nothing when the provider has no answer, for a read, or when the call already has one', () async {
      final none = make((_) => null);
      await none.client.post(Uri.parse('http://x/document/parts/p1/extrude-features'), body: '{}');
      expect(none.seen.single.url.queryParameters, isEmpty);
      final t = make((_) => 'f');
      await t.client.get(Uri.parse('http://x/document/parts/p1/features'));
      await t.client.post(Uri.parse('http://x/document/parts/p1/bevel-pair-features/jobs'), body: '{}');
      await t.client.post(Uri.parse('http://x/document/parts/p1/extrude-features?insert_before=mine'), body: '{}');
      expect(t.seen.map((r) => r.url.queryParameters), [{}, {}, {'insert_before': 'mine'}]);
      final off = InsertBeforeClient(MockClient((r) async => http.Response('{}', 200)));
      await off.post(Uri.parse('http://x/document/parts/p1/extrude-features'), body: '{}');
    });
  });
}
