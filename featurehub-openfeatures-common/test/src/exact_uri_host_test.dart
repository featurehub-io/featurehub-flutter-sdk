// A host name with a % in it is refused, as it is most likely a mistyped
// password (featurehub-protocol.yaml
// featurehub_edge.request_url.host_name_escapes).
library;

import 'package:featurehub_openfeatures_common/src/transport/exact_uri.dart';
import 'package:test/test.dart';

void main() {
  for (final rest in ['', '/juad', '?token=uni', ':80/juad']) {
    for (final host in [
      'kwong-pastry%40edge',
      'kwong-pastry%2Fx',
      'Kwong-Pastry%C3%A9',
      // (an escape Dart decodes, so that no % is left in its own error)
      'kwong%2Dpastry',
      'kwong%41pastry',
      'chago@kwong-pastry%40edge',
    ]) {
      test('http://$host$rest is refused, without quoting it', () {
        expect(
          () => exactUri('http://$host$rest'),
          throwsA(
            isA<FormatException>()
                .having((e) => e.source, 'source', isNull)
                .having(
                  (e) => '$e'.toLowerCase(),
                  'text',
                  allOf(isNot(contains('pastry')), isNot(contains('%'))),
                ),
          ),
        );
      });
    }

    for (final host in ['[fe80::1%25en0]', 'chago:kwong%40@edge', 'edge']) {
      test('http://$host$rest is not', () {
        expect(exactUri('http://$host$rest').hasAuthority, true);
      });
    }
  }
  test('nor is a path or query with one', () {
    const url = 'http://edge/juad%40x?token=%40';
    expect('${exactUri(url)}', url);
  });
}
