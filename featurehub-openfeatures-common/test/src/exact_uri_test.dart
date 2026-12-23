import 'package:featurehub_openfeatures_common/src/transport/exact_uri.dart';
import 'package:test/test.dart';

void main() {
  const url = 'https://edge.example.com/%6auad?t=%7e%41&flag';

  test('keeps the path and query, and is otherwise the same Uri', () {
    final uri = exactUri(url);
    expect(uri.query, 't=%7e%41&flag');
    expect('$uri', url);
    expect('${uri.removeFragment().normalizePath()}', url);
    expect(uri.path, '/%6auad');
    expect(uri.pathSegments, ['juad']);
    expect(uri, exactUri(url));
    expect(uri.hashCode, exactUri(url).hashCode);
    expect(uri == Uri.parse(url), Uri.parse(url) == uri);
    expect('${exactUri('$url#chago')}', url);
    expect('${uri.resolve('/tofu')}', 'https://edge.example.com/tofu');
  });

  test('only what a URL cannot have is encoded', () {
    for (final (given, sent) in [
      ('t=a b%7e', 't=a%20b%7e'),
      (
        't=%7e\r\nx-featurehub: userkey=ling',
        't=%7ex-featurehub:%20userkey=ling',
      ),
      ('t=50%&%7e', 't=50%25&%7e'),
      ('t=鄺%7e', 't=%E9%84%BA%7e'),
    ]) {
      expect(
        '${exactUri('https://edge.example.com/?$given')}',
        'https://edge.example.com/?$sent',
      );
    }
  });
}
