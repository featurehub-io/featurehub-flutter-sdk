// Runs against a real Redis when FEATUREHUB_TEST_REDIS is set to host:port,
// e.g.
//
//   docker run -d --rm -p 16379:6379 redis:7.2-alpine
//   FEATUREHUB_TEST_REDIS=localhost:16379 dart test
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_store_redis/featurehub_openfeatures_store_redis.dart';
import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart'
    show FeatureHubProvider;
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:openfeature_dart_server_sdk/feature_provider.dart'
    show ProviderException;
import 'package:redis/redis.dart' show RedisConnection;
import 'package:test/test.dart';

final _server = Platform.environment['FEATUREHUB_TEST_REDIS'];

/// Passes connections on to Redis, so that Redis can seem to fail and return.
class _Proxy {
  final int port;
  final String _host;
  final int _to;
  ServerSocket? _server;
  final _sockets = <Socket>[];

  _Proxy(this.port, this._host, this._to);

  /// A port nothing is listening on.
  static Future<int> freePort() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close();
    return port;
  }

  Future<void> start() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    _server!.listen((client) async {
      final redis = await Socket.connect(_host, _to);
      _sockets.addAll([client, redis]);
      client.listen(redis.add, onError: (_) {}, onDone: redis.destroy);
      redis.listen(client.add, onError: (_) {}, onDone: client.destroy);
    });
  }

  Future<void> stop() async {
    await _server?.close();
    for (final socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
  }
}

FeatureState _feature(String id, int version, String value) => FeatureState(
  id: id,
  key: 'key-$id',
  version: version,
  type: FeatureValueType.STRING,
  value: value,
);

void main() {
  group(
    'against Redis',
    () {
      late String host;
      late int port;
      // a fresh environment per test, so tests never share keys
      late String environment;

      setUp(() {
        final parts = _server!.split(':');
        host = parts[0];
        port = int.parse(parts[1]);
        environment = 'test-${Random().nextInt(1 << 32)}';
      });

      Future<PackageRedisCommands> connect() =>
          PackageRedisCommands.connect(host: host, port: port);

      test('commands work against Redis', () async {
        final a = await connect();
        final b = await connect();
        final key = 'featurehub_$environment';

        await a.set(key, 'one');
        expect(await b.get(key), 'one');
        expect(await a.get('${key}_missing'), isNull);

        // a transaction succeeds when the watched key is unchanged...
        await a.watch(key);
        expect(await a.setAll({key: 'two', '${key}_sha': 'x'}), true);
        expect(await b.get(key), 'two');

        // ...and fails when another connection changes it first
        await a.watch(key);
        await b.set(key, 'from b');
        expect(await a.setAll({key: 'three'}), false);
        expect(await b.get(key), 'from b');

        await a.close();
        await b.close();
      });

      test('processes share features through Redis', () async {
        final apiKey = 'default/$environment/key*secret';
        final repoA = ClientFeatureRepository();
        final repoB = ClientFeatureRepository();
        final storeA = await RedisFeatureStore.connect(host: host, port: port);
        final storeB = await RedisFeatureStore.connect(host: host, port: port);
        await storeA.attach(
          FeatureStoreTarget(
            repository: repoA,
            host: 'http://edge',
            apiKey: apiKey,
          ),
        );
        await storeB.attach(
          FeatureStoreTarget(
            repository: repoB,
            host: 'http://edge',
            apiKey: apiKey,
          ),
        );

        // process A receives features from FeatureHub; B picks them up
        repoA.notify(SSEResultState.features, [_feature('a', 1, 'shared')]);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await storeB.refresh();
        expect(repoB.evaluate('key-a').value, 'shared');

        // and a later update to B reaches A
        repoB.notify(SSEResultState.feature, _feature('a', 2, 'updated'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await storeA.refresh();
        expect(repoA.evaluate('key-a').value, 'updated');

        // a new process starts with the shared features
        final repoC = ClientFeatureRepository();
        final storeC = await RedisFeatureStore.fromUrl('redis://$host:$port/0');
        await storeC.attach(
          FeatureStoreTarget(
            repository: repoC,
            host: 'http://edge',
            apiKey: apiKey,
          ),
        );
        expect(repoC.readyness, Readyness.Ready);
        expect(repoC.evaluate('key-a').value, 'updated');

        for (final store in [storeA, storeB, storeC]) {
          await store.close();
        }
        for (final repo in [repoA, repoB, repoC]) {
          repo.shutdown();
        }
      });

      group('read-only', () {
        const interval = Duration(milliseconds: 50);
        late String apiKey;
        late ClientFeatureRepository writerRepo;
        late RedisFeatureStore writer;

        Future<void> until(FutureOr<bool> Function() condition) async {
          final deadline = DateTime.now().add(const Duration(seconds: 10));
          while (!await condition()) {
            if (DateTime.now().isAfter(deadline)) fail('timed out waiting');
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }

        setUp(() async {
          apiKey = 'default/$environment/key*secret';
          writerRepo = ClientFeatureRepository();
          writer = await RedisFeatureStore.connect(host: host, port: port);
          await writer.attach(
            FeatureStoreTarget(
              repository: writerRepo,
              host: 'http://edge',
              apiKey: apiKey,
            ),
          );
        });

        tearDown(() async {
          await writer.close();
          writerRepo.shutdown();
        });

        test('needs a user allowed only GET and MGET', () async {
          final admin = await RedisConnection().connect(host, port);
          final user = 'fiona-$environment';
          await admin.send_object([
            'ACL', 'SETUSER', user, 'on', '>chago', '~*', //
            '-@all', '+get', '+mget', '+auth', '+select',
          ]);
          final provider = FeatureHubProvider.readOnly(
            apiKey: apiKey,
            environment: const {},
            store: RedisFeatureStore.lazy(
              'redis://$user:chago@$host:$port/0',
              refreshInterval: interval,
            ),
          );
          writerRepo.notify(SSEResultState.features, [
            _feature('ling', 1, 'mango'),
          ]);
          final key = 'featurehub_$environment';
          await until(() async => await admin.get(key) != null);
          final before = await admin.get(key);

          await provider.initializeProvider(
            const EvaluationContext(attributes: {}),
          );
          Future<String> flag() async =>
              (await provider.getStringFlag('key-ling', 'none')).value;
          expect(await flag(), 'mango');

          provider.repository!.notify(
            SSEResultState.feature,
            _feature('orm', 1, 'local'),
          );
          await Future<void>.delayed(interval * 3);
          expect(await admin.get(key), before);

          writerRepo.notify(
            SSEResultState.feature,
            _feature('ling', 2, 'durian'),
          );
          await until(() async => await flag() == 'durian');
          await provider.shutdownProvider();
          await admin.send_object(['ACL', 'DELUSER', user]);
          await admin.get_connection().close();
        });

        test('becomes ready when Redis can be reached, and survives losing '
            'it', () async {
          final proxy = _Proxy(await _Proxy.freePort(), host, port);
          final provider = FeatureHubProvider.readOnly(
            apiKey: apiKey,
            environment: const {},
            waitForReady: const Duration(milliseconds: 100),
            store: RedisFeatureStore.lazy(
              'redis://127.0.0.1:${proxy.port}',
              refreshInterval: interval,
            ),
          );
          Future<String> flag() async =>
              (await provider.getStringFlag('key-ling', 'none')).value;
          await expectLater(
            provider.initializeProvider(
              const EvaluationContext(attributes: {}),
            ),
            throwsA(isA<ProviderException>()),
          );
          writerRepo.notify(SSEResultState.features, [
            _feature('ling', 1, 'mango'),
          ]);
          expect(await flag(), 'none');

          await proxy.start();
          await until(() async => await flag() == 'mango');

          await proxy.stop();
          writerRepo.notify(
            SSEResultState.feature,
            _feature('ling', 2, 'durian'),
          );
          await Future<void>.delayed(interval * 3);
          expect(await flag(), 'mango');
          await proxy.start();
          await until(() async => await flag() == 'durian');

          await provider.shutdownProvider();
          await proxy.stop();
        });
      });
    },
    skip: _server == null
        ? 'set FEATUREHUB_TEST_REDIS=host:port to test against Redis'
        : false,
  );
}
