// A host name with a % in it is refused, as it is most likely a mistyped
// password (featurehub-protocol.yaml
// featurehub_edge.request_url.host_name_escapes).
library;

import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:featurehub_openfeatures_common/src/transport/exact_uri.dart';
import 'package:featurehub_openfeatures_common/src/transport/safe_text.dart';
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
      'kwong-pastry%25x',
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
  // what a browser takes for a host, and spaces and control characters
  for (final url in [
    '\u0001http://kwong%41pastry/juad',
    '\t http://kwong%41pastry/juad',
    'ht\ttp://kwong%41pastry/juad',
    'http:\n//kwong%41pastry/juad',
    'http:/kwong%41pastry/juad',
    'http:kwong%41pastry/juad',
    'http:///kwong%41pastry/juad',
    r'http:\\kwong%41pastry/juad',
    'https:///ling@kwong-pastry%C3%A9',
    r'http://\/kwong%41pastry/juad',
    r'http:/\kwong%41pastry/juad',
    r'http:\/kwong%41pastry/juad',
    r'HTTP:\/\/kwong%41pastry/juad',
    '//kwong%41pastry/juad',
    r'\\kwong%41pastry/juad',
    r'/\kwong%41pastry/juad',
  ]) {
    test('${Uri.encodeFull(url)} is refused', () {
      expect(() => exactUri(url), throwsFormatException);
      expect(safeText('chago $url').toLowerCase(), isNot(contains('kwong')));
    });
  }

  for (final url in [
    '/juad',
    'juad?token=uni',
    '/juad%40x?from=http://kwong%40edge/fwend',
    '?from=http://kwong%40edge/fwend?a=b%2Fc',
  ]) {
    test('the relative $url is as it is written', () {
      expect('${exactUri(url)}', url);
    });
  }

  // (Dio has its own way with a URL that does not start with http:)
  for (final (url, base) in [
    ('http:kwong%41pastry/juad', ''),
    ('http:/kwong%41pastry/juad', ''),
    (r'http://\/kwong%41pastry/juad', ''),
    ('//kwong%41pastry/juad', ''),
    (r'\\kwong%41pastry/juad', ''),
    (r'HTTP:/\kwong%41pastry/juad', ''),
    (' http://kwong%41pastry/juad', ''),
    ('/juad', 'http://kwong%41pastry'),
  ]) {
    test('Dio is not given $base$url', () async {
      final asked = <Uri>[];
      final dio = Dio(BaseOptions(baseUrl: base))
        ..httpClientAdapter = _Asked(asked);
      await expectLater(ExactUriDio(dio).get<Object?>(url), throwsA(anything));
      expect(asked, isEmpty);
    });
  }

  for (final base in ['', 'http://edge']) {
    test('Dio is given a relative one (base "$base")', () async {
      final asked = <Uri>[];
      final dio = Dio(BaseOptions(baseUrl: base))
        ..httpClientAdapter = _Asked(asked);
      await ExactUriDio(dio).get<Object?>('/fh%20x/juad?token=%40');
      expect('${asked.single}', '$base/fh%20x/juad?token=%40');
    });
  }

  test('nor is a path or query with one', () {
    const url = 'http://edge/juad%40x?token=%40';
    expect('${exactUri(url)}', url);
  });
}

/// Records the URLs it is [asked] for.
class _Asked implements HttpClientAdapter {
  final List<Uri> asked;

  _Asked(this.asked);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options.uri);
    return ResponseBody.fromString('', 200);
  }

  @override
  void close({bool force = false}) {}
}
