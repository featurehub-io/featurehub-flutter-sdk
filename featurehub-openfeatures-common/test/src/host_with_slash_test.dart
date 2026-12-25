import 'package:featurehub_openfeatures_common/src/transport/edge_request.dart';
import 'package:test/test.dart';

void main() {
  test('a host may end in a slash', () {
    for (final host in [
      'https://edge.example.com/base',
      'https://edge.example.com/base/',
      'https://edge.example.com/base//',
      'https://edge.example.com/base/?team=kwong',
    ]) {
      // polling adds /features to it
      expect(EdgeHost(host).base, 'https://edge.example.com/base');
      expect(
        EdgeHost(host).streamUrl('env/key'),
        startsWith('https://edge.example.com/base/features/env/key?'),
      );
    }
  });

  test('a server named features keeps its name', () {
    for (final host in [
      'http://features',
      'http://features/',
      'http://features/features/',
      'http://features/?team=kwong',
    ]) {
      expect(EdgeHost(host).base, 'http://features');
    }
  });
}
