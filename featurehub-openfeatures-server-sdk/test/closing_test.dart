// Closing a provider closes everything the application gave it, once each,
// though one of them fails or closes the provider itself
// (featurehub-protocol.yaml repository.connection_events.closing; conformance
// listeners-still-true).
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    as fh;
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:test/test.dart';

class _Closing {
  final String name;
  final List<String> closed;
  final Future<void>? Function() onClose;
  _Closing(this.name, this.closed, this.onClose);

  Future<void>? close() {
    closed.add(name);
    return onClose();
  }
}

class _Store implements fh.FeatureStore {
  final _Closing closing;
  _Store(this.closing);

  @override
  bool get connected => true;
  @override
  Future<void> attach(fh.FeatureStoreTarget target) async {}
  @override
  Future<void> close() async => await closing.close();
}

class _Interceptor extends fh.ValueInterceptor {
  final _Closing closing;
  _Interceptor(this.closing);

  @override
  fh.ValueMatch matched(String key, FeatureState? featureState) =>
      fh.ValueMatch.none;
  @override
  void close() => closing.close();
}

class _Transport implements fh.FeatureHubTransport {
  final fh.ClientFeatureRepository repository;
  final _Closing closing;
  _Transport(this.repository, this.closing);

  @override
  Future<void> start() async =>
      repository.notify(SSEResultState.features, <FeatureState>[]);
  @override
  Future<void> contextChanged() async {}
  @override
  Future<void> refreshIfStale() async {}
  @override
  Future<void> close() async => await closing.close();
}

void main() {
  for (final closes in [false, true]) {
    for (final faulty in ['transport', 'store 1', 'interceptor 1']) {
      test('the $faulty ${closes ? 'closes the provider' : 'fails'} as it is '
          'closed', () async {
        final closed = <String>[];
        late FeatureHubProvider provider;
        _Closing closing(String name) => _Closing(name, closed, () {
          if (name != faulty) return null;
          if (!closes) throw StateError('no more char-siu');
          return provider.shutdownProvider();
        });
        provider = FeatureHubProvider(
          host: 'http://kwong.test',
          apiKey: 'default/env/key',
          transportFactory: (target) =>
              _Transport(target.repository, closing('transport')),
          stores: [_Store(closing('store 1')), _Store(closing('store 2'))],
          interceptors: [
            _Interceptor(closing('interceptor 1')),
            _Interceptor(closing('interceptor 2')),
          ],
        );
        await provider.initializeProvider(
          const EvaluationContext(attributes: {'targetingKey': 'ling'}),
        );
        await provider.shutdownProvider().timeout(const Duration(seconds: 5));
        await provider.shutdownProvider();
        expect(
          closed,
          unorderedEquals([
            'transport',
            'store 1',
            'store 2',
            'interceptor 1',
            'interceptor 2',
          ]),
        );
      });
    }
  }
}
