import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart';
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart';
import 'package:featurehub_openfeatures_server_sdk/src/environment.dart';
import 'package:openfeature_dart_server_sdk/client.dart';
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:openfeature_dart_server_sdk/feature_provider.dart';
import 'package:openfeature_dart_server_sdk/open_feature_api.dart';
import 'package:openfeature_dart_server_sdk/provider_lifecycle.dart';
import 'package:test/test.dart';

/// A transport that delivers [features] (computed from the context header
/// for server-evaluated keys) straight into the repository.
class _FakeTransport implements FeatureHubTransport {
  final ClientFeatureRepository repository;
  List<FeatureState> Function(String? header) features;
  bool fail;
  Duration delay;
  final headers = <String?>[];
  bool closed = false;

  _FakeTransport(
    this.repository,
    this.features, {
    this.fail = false,
    this.delay = Duration.zero,
  });

  Future<void> _deliver() async {
    final header = repository.clientContext.generateHeader();
    headers.add(header);
    await Future<void>.delayed(delay);
    if (fail) {
      repository.notify(SSEResultState.failure, null);
    } else {
      repository.notify(SSEResultState.features, features(header));
    }
  }

  // like a streaming connection, starting does not wait for the features
  @override
  Future<void> start() async => unawaited(_deliver());

  @override
  Future<void> contextChanged() => _deliver();

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async => closed = true;
}

FeatureRolloutStrategyAttribute _attr(String field, List<dynamic> values) =>
    FeatureRolloutStrategyAttribute(
      conditional: RolloutStrategyAttributeConditional.EQUALS,
      fieldName: field,
      values: values,
      type: RolloutStrategyFieldType.STRING,
    );

List<FeatureState> _bundle([String? header]) => [
  FeatureState(
    id: 'f-flag',
    key: 'flag',
    version: 1,
    type: FeatureValueType.BOOLEAN,
    value: true,
  ),
  FeatureState(
    id: 'f-colour',
    key: 'colour',
    version: 2,
    type: FeatureValueType.STRING,
    value: 'blue',
    strategies: [
      FeatureRolloutStrategy(
        id: 'nz-users',
        value: 'green',
        attributes: [
          _attr('country', ['new_zealand']),
        ],
      ),
    ],
  ),
  FeatureState(
    id: 'f-limit',
    key: 'limit',
    version: 1,
    type: FeatureValueType.NUMBER,
    value: 10,
  ),
  FeatureState(
    id: 'f-rate',
    key: 'rate',
    version: 1,
    type: FeatureValueType.NUMBER,
    value: 0.25,
  ),
  FeatureState(
    id: 'f-config',
    key: 'config',
    version: 1,
    type: FeatureValueType.JSON,
    value: '{"retries": 3}',
  ),
  FeatureState(
    id: 'f-empty',
    key: 'empty',
    version: 1,
    type: FeatureValueType.STRING,
  ),
  // server-evaluated: the value is the shop from the context header
  FeatureState(
    id: 'f-who',
    key: 'who',
    version: 1,
    type: FeatureValueType.STRING,
    value: RegExp(r'shop=([^,]*)').firstMatch(header ?? '')?[1] ?? 'nobody',
    // the strategy the server applied, if any
    v: header == null ? null : 'by-user',
  ),
];

void main() {
  late OpenFeatureAPI api;
  _FakeTransport? transport;

  FeatureHubProvider provider(
    String apiKey, {
    bool fail = false,
    Duration delay = Duration.zero,
    bool catchAndReleaseMode = false,
    List<FeatureStore> stores = const [],
    List<ValueInterceptor> interceptors = const [],
    Duration waitForReady = const Duration(seconds: 2),
  }) => FeatureHubProvider(
    environment: const {},
    catchAndReleaseMode: catchAndReleaseMode,
    stores: stores,
    interceptors: interceptors,
    host: 'http://localhost',
    apiKey: apiKey,
    mode: FeatureHubUpdateMode.streaming,
    waitForReady: waitForReady,
    connectionFactory: (p) {
      final repository = ClientFeatureRepository();
      transport = _FakeTransport(repository, _bundle, fail: fail, delay: delay);
      return FeatureHubConnection(
        host: p.host,
        apiKey: p.apiKey,
        repository: repository,
        transport: transport,
      );
    },
  );

  setUp(() {
    api = OpenFeatureAPI();
    transport = null;
  });

  tearDown(OpenFeatureAPI.resetInstance);

  test('requires a host and api key', () {
    expect(
      () => FeatureHubProvider(host: '', apiKey: 'x', environment: const {}),
      throwsArgumentError,
    );
  });

  test('without a host and api key, requires stores', () {
    expect(
      () => FeatureHubProvider(environment: const {}),
      throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'host')),
    );
    final p = FeatureHubProvider(
      environment: const {},
      stores: [_RecordingStore([])],
    );
    expect(p.connectsToFeatureHub, false);
    expect(p.host, isNull);
    expect(p.apiKey, isNull);
    expect(p.clientEvaluated, true);
  });

  group('configuration from the environment', () {
    const host = 'http://edge.example.com';

    test('reads the host and client API key', () {
      final p = FeatureHubProvider(
        environment: const {
          'FEATUREHUB_EDGE_URL': host,
          'FEATUREHUB_CLIENT_API_KEY': 'env/key*client',
        },
      );
      expect(p.host, host);
      expect(p.apiKey, 'env/key*client');
      expect(p.clientEvaluated, true);
    });

    test('falls back to the server API key', () {
      final p = FeatureHubProvider(
        mode: FeatureHubUpdateMode.streaming,
        environment: const {
          'FEATUREHUB_EDGE_URL': host,
          'FEATUREHUB_SERVER_API_KEY': 'env/key',
        },
      );
      expect(p.apiKey, 'env/key');
      expect(p.clientEvaluated, false);
    });

    // conformance: server-default-mode
    test('a server-evaluated key streams by default, as a client one does', () {
      expect(
        FeatureHubProvider(
          environment: const {
            'FEATUREHUB_EDGE_URL': host,
            'FEATUREHUB_SERVER_API_KEY': 'lingling/kwong',
          },
        ).mode,
        FeatureHubUpdateMode.streaming,
      );
      // a mode, or a poll interval from the environment, chooses another
      expect(
        FeatureHubProvider(
          environment: const {
            'FEATUREHUB_EDGE_URL': host,
            'FEATUREHUB_SERVER_API_KEY': 'lingling/kwong',
            'FEATUREHUB_CONNECT_INTERVAL': '30s',
          },
        ).mode,
        FeatureHubUpdateMode.activePolling,
      );
      expect(
        FeatureHubProvider(
          mode: FeatureHubUpdateMode.passivePolling,
          pollInterval: Duration.zero,
          environment: const {
            'FEATUREHUB_EDGE_URL': host,
            'FEATUREHUB_SERVER_API_KEY': 'lingling/kwong',
          },
        ).mode,
        FeatureHubUpdateMode.passivePolling,
      );
    });

    test('prefers the client API key over the server one', () {
      final p = FeatureHubProvider(
        environment: const {
          'FEATUREHUB_EDGE_URL': host,
          'FEATUREHUB_SERVER_API_KEY': 'env/key',
          'FEATUREHUB_CLIENT_API_KEY': 'env/key*client',
        },
      );
      expect(p.apiKey, 'env/key*client');
    });

    test('arguments take precedence over the environment', () {
      final p = FeatureHubProvider(
        host: 'http://other',
        apiKey: 'other/key',
        pollInterval: const Duration(seconds: 7),
        environment: const {
          'FEATUREHUB_EDGE_URL': host,
          'FEATUREHUB_CLIENT_API_KEY': 'env/key*client',
          'FEATUREHUB_CONNECT_INTERVAL': '60s',
        },
      );
      expect(p.host, 'http://other');
      expect(p.apiKey, 'other/key');
      expect(p.pollInterval, const Duration(seconds: 7));
    });

    test('streams unless there is a poll interval', () {
      final streaming = FeatureHubProvider(
        environment: const {
          'FEATUREHUB_EDGE_URL': host,
          'FEATUREHUB_CLIENT_API_KEY': 'env/key*client',
        },
      );
      expect(streaming.mode, FeatureHubUpdateMode.streaming);
      expect(streaming.pollInterval, isNull);

      final polling = FeatureHubProvider(
        environment: const {
          'FEATUREHUB_EDGE_URL': host,
          'FEATUREHUB_CLIENT_API_KEY': 'env/key*client',
          'FEATUREHUB_CONNECT_INTERVAL': '15s',
        },
      );
      expect(polling.mode, FeatureHubUpdateMode.activePolling);
      expect(polling.pollInterval, const Duration(seconds: 15));

      final explicit = FeatureHubProvider(
        host: host,
        apiKey: 'env/key*client',
        pollInterval: const Duration(seconds: 5),
        environment: const {},
      );
      expect(explicit.mode, FeatureHubUpdateMode.activePolling);
    });

    test('an explicit mode wins', () {
      final p = FeatureHubProvider(
        mode: FeatureHubUpdateMode.streaming,
        environment: const {
          'FEATUREHUB_EDGE_URL': host,
          'FEATUREHUB_CLIENT_API_KEY': 'env/key*client',
          'FEATUREHUB_CONNECT_INTERVAL': '15s',
        },
      );
      expect(p.mode, FeatureHubUpdateMode.streaming);
      expect(p.pollInterval, isNull);
    });

    test('polling without an interval is an error', () {
      expect(
        () => FeatureHubProvider(
          host: host,
          apiKey: 'env/key*client',
          mode: FeatureHubUpdateMode.activePolling,
          environment: const {},
        ),
        throwsArgumentError,
      );
    });

    test('a missing host or key, or a bad interval, is an error', () {
      expect(
        () => FeatureHubProvider(
          environment: const {'FEATUREHUB_CLIENT_API_KEY': 'env/key*client'},
        ),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'host')),
      );
      expect(
        () => FeatureHubProvider(
          environment: const {'FEATUREHUB_EDGE_URL': host},
        ),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'apiKey')),
      );
      // 0 polls once; anything else must be at least 5 seconds
      for (final bad in ['soon', '-5s', '4s', '30', '1m30s']) {
        expect(
          () => FeatureHubProvider(
            environment: {
              'FEATUREHUB_EDGE_URL': host,
              'FEATUREHUB_CLIENT_API_KEY': 'env/key*client',
              'FEATUREHUB_CONNECT_INTERVAL': bad,
            },
          ),
          throwsArgumentError,
          reason: bad,
        );
      }
      for (final good in ['0', '0s', '5s', '1.5m']) {
        FeatureHubProvider(
          environment: {
            'FEATUREHUB_EDGE_URL': host,
            'FEATUREHUB_CLIENT_API_KEY': 'env/key*client',
            'FEATUREHUB_CONNECT_INTERVAL': good,
          },
        );
      }
    });

    // conformance: environment-mode-selection, environment-connect-interval,
    // environment-durations, environment-names
    group('FEATUREHUB_CONNECT_TYPE and FEATUREHUB_CONNECT_INTERVAL', () {
      FeatureHubProvider withEnv(
        Map<String, String> env, {
        String key = 'env/key*client',
        FeatureHubUpdateMode? mode,
        Duration? pollInterval,
      }) => FeatureHubProvider(
        mode: mode,
        pollInterval: pollInterval,
        environment: {
          'FEATUREHUB_EDGE_URL': host,
          'FEATUREHUB_CLIENT_API_KEY': key,
          ...env,
        },
      );

      test('active, passive and streaming choose the mode, in any case', () {
        final active = withEnv({
          'FEATUREHUB_CONNECT_TYPE': 'ACTIVE',
          'FEATUREHUB_CONNECT_INTERVAL': '30s',
        });
        expect(active.mode, FeatureHubUpdateMode.activePolling);
        expect(active.pollInterval, const Duration(seconds: 30));

        final passive = withEnv({
          'FEATUREHUB_CONNECT_TYPE': ' passive ',
          'FEATUREHUB_CONNECT_INTERVAL': '5000ms',
        });
        expect(passive.mode, FeatureHubUpdateMode.passivePolling);
        expect(passive.pollInterval, const Duration(seconds: 5));

        final streaming = withEnv({
          'FEATUREHUB_CONNECT_TYPE': 'Streaming',
          'FEATUREHUB_CONNECT_INTERVAL': '30s',
        });
        expect(streaming.mode, FeatureHubUpdateMode.streaming);
        expect(streaming.pollInterval, isNull);

        expect(
          () => withEnv({'FEATUREHUB_CONNECT_TYPE': 'sometimes'}),
          throwsArgumentError,
        );
      });

      test('active and passive need an interval: there is no default', () {
        for (final type in ['active', 'passive']) {
          expect(
            () => withEnv({'FEATUREHUB_CONNECT_TYPE': type}),
            throwsA(
              isA<ArgumentError>().having(
                (e) => e.message,
                'message',
                contains('FEATUREHUB_CONNECT_INTERVAL'),
              ),
            ),
            reason: type,
          );
        }
        // the interval in code serves too
        expect(
          withEnv({
            'FEATUREHUB_CONNECT_TYPE': 'passive',
          }, pollInterval: Duration.zero).mode,
          FeatureHubUpdateMode.passivePolling,
        );
      });

      test('a mode in code wins, but still takes the interval', () {
        final p = withEnv({
          'FEATUREHUB_CONNECT_TYPE': 'passive',
          'FEATUREHUB_CONNECT_INTERVAL': '1m',
        }, mode: FeatureHubUpdateMode.activePolling);
        expect(p.mode, FeatureHubUpdateMode.activePolling);
        expect(p.pollInterval, const Duration(minutes: 1));

        final inCode = withEnv({
          'FEATUREHUB_CONNECT_INTERVAL': '1m',
        }, pollInterval: const Duration(seconds: 10));
        expect(inCode.pollInterval, const Duration(seconds: 10));
      });

      test('a server-evaluated key takes its mode from the environment', () {
        expect(
          withEnv({
            'FEATUREHUB_CONNECT_TYPE': 'streaming',
          }, key: 'sirilak/key').mode,
          FeatureHubUpdateMode.streaming,
        );
      });

      test('your own server is polled actively unless passive is chosen', () {
        FeatureHubProvider snapshot(Map<String, String> env) =>
            FeatureHubProvider(
              featuresUrl: 'http://features.example.com/features',
              environment: env,
            );
        expect(
          snapshot({'FEATUREHUB_CONNECT_INTERVAL': '30s'}).mode,
          FeatureHubUpdateMode.activePolling,
        );
        expect(
          snapshot({
            'FEATUREHUB_CONNECT_TYPE': 'passive',
            'FEATUREHUB_CONNECT_INTERVAL': '30s',
          }).mode,
          FeatureHubUpdateMode.passivePolling,
        );
        // no default interval, and never streamed
        expect(() => snapshot({}), throwsArgumentError);
        expect(
          () => snapshot({'FEATUREHUB_CONNECT_TYPE': 'streaming'}),
          throwsArgumentError,
        );
      });

      test('the legacy FEATUREHUB_POLL_INTERVAL is not read', () {
        final p = withEnv({'FEATUREHUB_POLL_INTERVAL': '30'});
        expect(p.mode, FeatureHubUpdateMode.streaming);
        expect(p.pollInterval, isNull);
      });

      test('the timeouts for the mode are read', () {
        final polling = withEnv({
          'FEATUREHUB_CONNECT_INTERVAL': '30s',
          'FEATUREHUB_POLLING_REQ_TIMEOUT': '2s',
          'FEATUREHUB_SSE_CONNECT_TIMEOUT': '3s',
          'FEATUREHUB_SSE_READ_TIMEOUT': '6m',
        });
        expect(polling.requestTimeout, const Duration(seconds: 2));
        expect(polling.connectTimeout, isNull);
        expect(polling.readTimeout, isNull);

        final streaming = withEnv({
          'FEATUREHUB_POLLING_REQ_TIMEOUT': '2s',
          'FEATUREHUB_SSE_CONNECT_TIMEOUT': '3s',
          'FEATUREHUB_SSE_READ_TIMEOUT': '6m',
        });
        expect(streaming.requestTimeout, isNull);
        expect(streaming.connectTimeout, const Duration(seconds: 3));
        expect(streaming.readTimeout, const Duration(minutes: 6));

        expect(
          () => withEnv({'FEATUREHUB_SSE_READ_TIMEOUT': '300'}),
          throwsArgumentError,
        );
      });

      test('the reconnect policy takes its delays from the environment', () {
        final p = withEnv({
          'FEATUREHUB_SSE_INITIAL_RETRY_DELAY': '500ms',
          'FEATUREHUB_SSE_MAX_RETRY_DELAY': '2m',
          'FEATUREHUB_SSE_BACKOFF_MULTIPLIER': '1.5',
        });
        expect(p.reconnectPolicy.delay, const Duration(milliseconds: 500));
        expect(p.reconnectPolicy.maxDelay, const Duration(minutes: 2));
        expect(p.reconnectPolicy.backoffMultiplier, 1.5);
        expect(
          p.reconnectPolicy.serverErrorDelay,
          defaultReconnectPolicy.serverErrorDelay,
        );
        expect(withEnv({}).reconnectPolicy, same(defaultReconnectPolicy));

        for (final bad in ['0.5', '2x', '-1']) {
          expect(
            () => withEnv({'FEATUREHUB_SSE_BACKOFF_MULTIPLIER': bad}),
            throwsArgumentError,
            reason: bad,
          );
        }

        // a policy in code wins
        const mine = ReconnectPolicy(delay: Duration(seconds: 9));
        expect(
          FeatureHubProvider(
            reconnectPolicy: mine,
            environment: const {
              'FEATUREHUB_EDGE_URL': host,
              'FEATUREHUB_CLIENT_API_KEY': 'env/key*client',
              'FEATUREHUB_SSE_INITIAL_RETRY_DELAY': '1s',
            },
          ).reconnectPolicy,
          same(mine),
        );
      });

      test('durations take one number and a lowercase unit, or 0', () {
        for (final (value, expected) in [
          ('0', Duration.zero),
          ('0s', Duration.zero),
          ('30s', const Duration(seconds: 30)),
          ('500ms', const Duration(milliseconds: 500)),
          ('1.5m', const Duration(seconds: 90)),
          ('1h', const Duration(hours: 1)),
        ]) {
          expect(
            FeatureHubEnvironment.parseDuration(value),
            expected,
            reason: value,
          );
        }
        for (final bad in [
          '30',
          '1.5',
          '1m30s',
          '-30s',
          '+30s',
          '30 s',
          '30S',
          '1us',
          '.5s',
          'ten',
        ]) {
          expect(FeatureHubEnvironment.parseDuration(bad), isNull, reason: bad);
        }
        // trimmed before it is matched
        expect(
          withEnv({'FEATUREHUB_CONNECT_INTERVAL': ' 30s '}).pollInterval,
          const Duration(seconds: 30),
        );
      });
    });
  });

  group('client-evaluated key', () {
    late FeatureHubProvider p;

    setUp(() async {
      p = provider('env/key*secret');
      await api.setProviderAndWait(p);
    });

    test('resolves every type', () async {
      final client = api.getClient('test');
      expect(await client.getBooleanFlag('flag', defaultValue: false), true);
      expect(await client.getStringFlag('colour', defaultValue: ''), 'blue');
      expect(await client.getIntegerFlag('limit', defaultValue: 0), 10);
      expect(await client.getDoubleFlag('rate', defaultValue: 0), 0.25);
      expect(await client.getObjectFlag('config', defaultValue: {}), {
        'retries': 3,
      });
    });

    test('matching strategies give TARGETING_MATCH with a variant', () async {
      final client = api.getClient('test');
      final details = await client.getStringEvaluationDetails(
        'colour',
        defaultValue: '',
        context: const EvaluationContext(
          targetingKey: 'u1',
          attributes: {'country': 'new_zealand'},
        ),
      );
      expect(details.value, 'green');
      expect(details.reason, 'TARGETING_MATCH');
      expect(details.variant, 'nz-users');
      expect(details.flagMetadata['featureVersion'], 2);

      final other = await client.getStringEvaluationDetails(
        'colour',
        defaultValue: '',
        context: const EvaluationContext(attributes: {'country': 'australia'}),
      );
      expect(other.value, 'blue');
      expect(other.reason, 'STATIC');
    });

    test('never refetches for a new context', () async {
      final client = api.getClient('test');
      for (final country in ['a', 'b', 'c']) {
        await client.getStringFlag(
          'colour',
          defaultValue: '',
          context: EvaluationContext(attributes: {'country': country}),
        );
      }
      expect(transport!.headers, hasLength(1));
    });

    test('errors', () async {
      final client = api.getClient('test');

      final missing = await client.getBooleanEvaluationDetails(
        'missing',
        defaultValue: true,
      );
      expect(missing.value, true);
      expect(missing.errorCode, ErrorCode.FLAG_NOT_FOUND);

      final mismatch = await client.getBooleanEvaluationDetails(
        'colour',
        defaultValue: false,
      );
      expect(mismatch.errorCode, ErrorCode.TYPE_MISMATCH);

      final empty = await client.getStringEvaluationDetails(
        'empty',
        defaultValue: 'd',
      );
      expect(empty.value, 'd');
      expect(empty.reason, 'DISABLED');
      expect(empty.errorCode, isNull);

      final invalid = await client.getStringEvaluationDetails(
        'colour',
        defaultValue: 'd',
        context: const EvaluationContext(
          attributes: {
            'nested': {'a': 1},
          },
        ),
      );
      expect(invalid.errorCode, ErrorCode.INVALID_CONTEXT);
    });

    test('announces changed flags', () async {
      final events = <ProviderLifecycleEvent>[];
      final sub = p.providerEvents.listen(events.add);

      p.repository!.notify(SSEResultState.feature, {
        'id': 'f-flag',
        'key': 'flag',
        'version': 2,
        'type': 'BOOLEAN',
        'value': false,
        'l': false,
      });
      await Future<void>.delayed(Duration.zero);

      expect(
        events.single.type,
        ProviderLifecycleEventType.PROVIDER_CONFIGURATION_CHANGED,
      );
      expect(events.single.flagsChanged, ['flag']);
      expect(
        await api.getClient('test').getBooleanFlag('flag', defaultValue: true),
        false,
      );
      await sub.cancel();
    });

    test('a lost connection is not stale', () async {
      final events = <ProviderLifecycleEventType>[];
      final sub = p.providerEvents.listen((e) => events.add(e.type));

      p.repository!.notify(SSEResultState.bye, null);
      p.repository!.notify(SSEResultState.features, _bundle());
      await Future<void>.delayed(Duration.zero);

      expect(events, isEmpty);
      await sub.cancel();
    });

    test('a rejection after features is stale, and keeps resolving', () async {
      final events = <ProviderLifecycleEvent>[];
      final sub = p.providerEvents.listen(events.add);

      p.repository!.notify(SSEResultState.failure, null);
      await Future<void>.delayed(Duration.zero);

      expect(events.map((e) => e.type), [
        ProviderLifecycleEventType.PROVIDER_STALE,
      ]);
      expect(events.single.message, contains('will not be updated again'));
      final client = api.getClient('test');
      expect(await client.getBooleanFlag('flag', defaultValue: false), true);
      await sub.cancel();
    });

    test('shutdown closes the connection', () async {
      await api.dispose();
      expect(transport!.closed, true);
    });

    test('once shut down, it cannot be initialized again', () async {
      await api.dispose();
      final first = transport;
      await expectLater(
        p.initializeProvider(const EvaluationContext(attributes: {})),
        throwsA(
          isA<ProviderException>().having(
            (e) => e.code,
            'code',
            ErrorCode.PROVIDER_FATAL,
          ),
        ),
      );
      expect(identical(transport, first), true, reason: 'nothing started');
    });
  });

  test('catch and release can be switched on at creation', () async {
    final p = provider('env/key*secret', catchAndReleaseMode: true);
    final events = <ProviderLifecycleEvent>[];
    p.providerEvents.listen(events.add);

    await api.setProviderAndWait(p);
    expect(p.catchAndReleaseMode, true);
    expect(p.repository!.catchAndReleaseMode, true);
    final client = api.getClient('test');
    expect(await client.getBooleanFlag('flag', defaultValue: false), true);

    // an update is held back...
    p.repository!.notify(SSEResultState.feature, {
      'id': 'f-flag',
      'key': 'flag',
      'version': 2,
      'type': 'BOOLEAN',
      'value': false,
      'l': false,
    });
    await Future<void>.delayed(Duration.zero);
    expect(await client.getBooleanFlag('flag', defaultValue: true), true);
    expect(events.map((e) => e.type), [
      ProviderLifecycleEventType.PROVIDER_READY,
    ]);

    // ...until it is released
    await p.release();
    await Future<void>.delayed(Duration.zero);
    expect(await client.getBooleanFlag('flag', defaultValue: true), false);
    expect(
      events.last.type,
      ProviderLifecycleEventType.PROVIDER_CONFIGURATION_CHANGED,
    );
    expect(events.last.flagsChanged, ['flag']);
  });

  group('read-only', () {
    const key = 'default/env-1/key*secret';

    FeatureState feature(String value, {String id = 'ling', int version = 1}) =>
        FeatureState(
          id: id,
          key: id,
          version: version,
          type: FeatureValueType.STRING,
          value: value,
        );

    Future<String> flag(String key) =>
        api.getClient('test').getStringFlag(key, defaultValue: 'none');

    test('resolves from the store, and ignores the host', () async {
      final edge = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var requests = 0;
      edge.listen((request) {
        requests++;
        request.response.close();
      });
      final store = _SharedStore([
        FeatureState(
          id: 'ling',
          key: 'ling',
          version: 1,
          type: FeatureValueType.STRING,
          value: 'mango',
          strategies: [
            FeatureRolloutStrategy(
              id: 'isaan',
              value: 'durian',
              attributes: [
                FeatureRolloutStrategyAttribute(
                  conditional: RolloutStrategyAttributeConditional.EQUALS,
                  fieldName: 'country',
                  values: ['thailand'],
                  type: RolloutStrategyFieldType.STRING,
                ),
              ],
            ),
          ],
        ),
      ]);
      final p = FeatureHubProvider.readOnly(
        store: store,
        environment: {
          'FEATUREHUB_EDGE_URL': 'http://localhost:${edge.port}',
          'FEATUREHUB_CLIENT_API_KEY': key,
          'FEATUREHUB_CONNECT_TYPE': 'nonsense',
          'FEATUREHUB_CONNECT_INTERVAL': '1',
        },
      );
      await api.setProviderAndWait(p);
      expect(p.readOnly, true);
      expect(p.host, isNull);
      expect(p.connectsToFeatureHub, false);
      expect(store.target!.readOnly, true);
      expect(store.target!.host, isNull);
      expect(store.target!.environmentId, 'env-1');
      expect(await flag('ling'), 'mango');
      expect(
        await api
            .getClient('test')
            .getStringFlag(
              'ling',
              defaultValue: 'none',
              context: const EvaluationContext(
                attributes: {'country': 'thailand'},
              ),
            ),
        'durian',
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(requests, 0);
      await edge.close();
    });

    test('becomes ready when features appear after the deadline', () async {
      final store = _SharedStore([]);
      final p = FeatureHubProvider.readOnly(
        apiKey: key,
        store: store,
        environment: const {},
        waitForReady: const Duration(milliseconds: 20),
      );
      final events = <ProviderLifecycleEventType>[];
      p.providerEvents.listen((e) => events.add(e.type));
      await expectLater(
        api.setProviderAndWait(p),
        throwsA(
          isA<ProviderException>().having(
            (e) => e.code,
            'code',
            ErrorCode.GENERAL,
          ),
        ),
      );
      expect(store.events, ['attach env-1'], reason: 'it is not closed');
      final early = await p.getStringFlag('ling', 'none');
      expect(early.errorCode, ErrorCode.PROVIDER_NOT_READY);

      store.load([feature('mango')]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await flag('ling'), 'mango');
      store.load([feature('durian', version: 2)]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await flag('ling'), 'durian');
      expect(events, [
        ProviderLifecycleEventType.PROVIDER_ERROR,
        ProviderLifecycleEventType.PROVIDER_READY,
        ProviderLifecycleEventType.PROVIDER_CONFIGURATION_CHANGED,
      ]);

      await p.shutdownProvider();
      expect(store.events, ['attach env-1', 'close']);
    });

    test('can be initialized again while it is not ready', () async {
      final store = _SharedStore([]);
      final p = FeatureHubProvider.readOnly(
        apiKey: key,
        store: store,
        environment: const {},
        waitForReady: const Duration(milliseconds: 20),
      );
      const context = EvaluationContext(attributes: {});
      await expectLater(
        p.initializeProvider(context),
        throwsA(isA<ProviderException>()),
      );
      final again = p.initializeProvider(context);
      store.load([feature('mango')]);
      await again;
      expect(store.events, ['attach env-1'], reason: 'it stays attached');
      expect((await p.getStringFlag('ling', 'none')).value, 'mango');
      await p.shutdownProvider();
    });

    test('does not become ready once shut down', () async {
      final store = _SharedStore([]);
      final p = FeatureHubProvider.readOnly(
        apiKey: key,
        store: store,
        environment: const {},
        waitForReady: const Duration(milliseconds: 20),
      );
      final events = <ProviderLifecycleEventType>[];
      p.providerEvents.listen((e) => events.add(e.type));
      final initializing = p.initializeProvider(
        const EvaluationContext(attributes: {}),
      );
      await Future<void>.delayed(Duration.zero);
      final failed = expectLater(
        initializing,
        throwsA(isA<ProviderException>()),
      );
      await p.shutdownProvider();
      await failed;
      store.load([feature('mango')]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        events,
        isNot(contains(ProviderLifecycleEventType.PROVIDER_READY)),
      );
    });

    test(
      'attaches other stores first, so its features replace theirs',
      () async {
        final p = FeatureHubProvider.readOnly(
          apiKey: key,
          stores: [
            _RecordingStore([feature('local'), feature('local', id: 'orm')]),
          ],
          store: _SharedStore([feature('mango')]),
          environment: const {},
        );
        await api.setProviderAndWait(p);
        expect(await flag('ling'), 'mango');
        expect(await flag('orm'), 'none');
      },
    );

    test('requires a client-evaluated API key', () {
      void refuses(String? apiKey, Map<String, String> environment) => expect(
        () => FeatureHubProvider.readOnly(
          apiKey: apiKey,
          store: _SharedStore([]),
          environment: environment,
        ),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'apiKey')),
      );
      refuses(null, const {});
      refuses(' ', const {});
      refuses(null, const {'FEATUREHUB_SERVER_API_KEY': 'env-1/key'});
      refuses('env-1/key', const {'FEATUREHUB_CLIENT_API_KEY': key});
      // no environment id: nothing is stored under one, so never ready
      refuses('lingling*orm', const {});
      refuses('/lingling*orm', const {});
      refuses('default//lingling*orm', const {});
    });

    test('ignores a server-evaluated key in the environment', () {
      final p = FeatureHubProvider.readOnly(
        store: _SharedStore([]),
        environment: const {
          'FEATUREHUB_CLIENT_API_KEY': key,
          'FEATUREHUB_SERVER_API_KEY': 'default/env-2/key',
        },
      );
      expect(p.apiKey, key);
    });

    test('is not chosen by leaving out the host', () {
      expect(
        () => FeatureHubProvider(
          apiKey: key,
          stores: [_SharedStore([])],
          environment: const {},
        ),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'host')),
      );
    });
  });

  test('stores are attached before connecting, and closed', () async {
    final store = _RecordingStore([
      FeatureState(
        id: 'f-flag',
        key: 'flag',
        version: 1,
        type: FeatureValueType.BOOLEAN,
        value: false,
      ),
    ]);
    final p = provider(
      'default/env-1/key*secret',
      delay: const Duration(milliseconds: 200),
      stores: [store],
    );

    // ready from the store's features, before FeatureHub has answered
    await api.setProviderAndWait(p);
    expect(transport!.headers, hasLength(1));
    expect(
      await api.getClient('test').getBooleanFlag('flag', defaultValue: true),
      false,
    );

    // FeatureHub's features then arrive, and the store sees them
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(
      await api.getClient('test').getBooleanFlag('flag', defaultValue: false),
      true,
    );
    expect(store.updates.single, isA<FeaturesReceived>());
    expect(store.updates.single.source, featureHubEdgeSource);

    await OpenFeatureAPI.resetInstance();
    expect(store.events, ['attach env-1', 'close']);
  });

  test('interceptors override values, and are closed', () async {
    final interceptor = _FlagOff();
    final p = provider('default/env-1/key*secret', interceptors: [interceptor]);
    await api.setProviderAndWait(p);
    await Future<void>.delayed(Duration.zero);

    // FeatureHub has flag on; the interceptor turns it off
    expect(
      await api.getClient('test').getBooleanFlag('flag', defaultValue: true),
      false,
    );
    expect(p.repository!.evaluate('flag').intercepted, true);

    await OpenFeatureAPI.resetInstance();
    expect(interceptor.closed, true);
  });

  // conformance: one-user
  group('a server-evaluated key is for one user:', () {
    late FeatureClient client;

    Future<FlagEvaluationDetails<String>> who(String? user, String shop) =>
        client.getStringEvaluationDetails(
          'who',
          defaultValue: 'tofu',
          context: EvaluationContext(
            targetingKey: user,
            attributes: {'shop': shop},
          ),
        );

    for (final (name, first, other) in [
      ('another user', 'ling', 'orm'),
      ('a sign-in', null, 'ling'),
      ('a sign-out', 'ling', null),
    ]) {
      test('$name is refused, and the first is still served', () async {
        await api.setProviderAndWait(provider('env/key'));
        client = api.getClient('test');
        expect((await who(first, 'pastry')).value, 'pastry');
        final sent = transport!.headers.length;

        // at once: the refused one holds up or changes nothing
        final [refused, served] = await Future.wait([
          who(other, 'chicken'),
          who(first, 'pastry'),
        ]);
        expect(refused.value, 'tofu');
        expect(refused.errorCode, ErrorCode.INVALID_CONTEXT);
        expect(refused.errorMessage, contains('create a new one'));
        expect(served.value, 'pastry');
        expect(transport!.headers, hasLength(sent), reason: 'none sent');

        // their own attributes may change
        expect((await who(first, 'chicken')).value, 'chicken');
      });
    }

    test('the user it was initialized with is the only one', () async {
      final p = provider('env/key');
      await p.initializeProvider(
        const EvaluationContext(attributes: {'targetingKey': 'ling'}),
      );
      final refused = await p.getStringFlag(
        'who',
        'tofu',
        context: {'targetingKey': 'orm'},
      );
      expect(refused.errorCode, ErrorCode.INVALID_CONTEXT);
      await p.shutdownProvider();
    });

    test('a resolution before the features arrive says who the user '
        'is', () async {
      final p = provider(
        'env/key',
        delay: const Duration(milliseconds: 100),
        waitForReady: const Duration(milliseconds: 20),
      );
      Future<ErrorCode?> error(String user) async => (await p.getStringFlag(
        'who',
        'tofu',
        context: {'targetingKey': user},
      )).errorCode;

      await expectLater(
        p.initializeProvider(const EvaluationContext(attributes: {})),
        throwsA(isA<ProviderException>()),
        reason: 'out of time',
      );
      expect(await error('ling'), ErrorCode.PROVIDER_NOT_READY);
      expect(await error('orm'), ErrorCode.INVALID_CONTEXT);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(await error('orm'), ErrorCode.INVALID_CONTEXT);
      await p.shutdownProvider();
    });

    test('a client-evaluated key is for any number', () async {
      await api.setProviderAndWait(provider('env/key*secret'));
      client = api.getClient('test');
      for (final user in ['ling', 'orm', null]) {
        expect((await who(user, 'pastry')).errorCode, isNull, reason: user);
      }
    });
  });

  group('server-evaluated key', () {
    test('refetches only when the context changes', () async {
      await api.setProviderAndWait(provider('env/key'));
      final client = api.getClient('test');

      Future<String> who(String shop) => client.getStringFlag(
        'who',
        defaultValue: '',
        context: EvaluationContext(attributes: {'shop': shop}),
      );

      expect(await who('pastry'), 'pastry');
      expect(await who('pastry'), 'pastry');
      expect(await who('chicken'), 'chicken');

      // the strategy the server applied is reported as the variant
      final details = await client.getStringEvaluationDetails(
        'who',
        defaultValue: '',
        context: EvaluationContext(attributes: {'shop': 'chicken'}),
      );
      expect(details.reason, 'TARGETING_MATCH');
      expect(details.variant, 'by-user');
      // the initial (empty) context, pastry, then chicken
      expect(transport!.headers, [null, 'shop=pastry', 'shop=chicken']);
    });

    test('concurrent resolutions never see another context', () async {
      await api.setProviderAndWait(
        provider('env/key', delay: const Duration(milliseconds: 5)),
      );
      final client = api.getClient('test');

      final shops = List.generate(10, (i) => 'shop$i');
      final results = await Future.wait([
        for (final shop in [...shops, ...shops.reversed])
          client.getStringFlag(
            'who',
            defaultValue: '',
            context: EvaluationContext(attributes: {'shop': shop}),
          ),
      ]);
      expect(results, [...shops, ...shops.reversed]);
    });

    // conformance: single-context
    test('a context change blocks every resolution until it arrives', () async {
      await api.setProviderAndWait(provider('env/key'));
      final client = api.getClient('test');
      EvaluationContext ctx(String shop) =>
          EvaluationContext(attributes: {'shop': shop});

      expect(
        await client.getStringFlag(
          'who',
          defaultValue: '',
          context: ctx('pastry'),
        ),
        'pastry',
      );
      transport!.delay = const Duration(milliseconds: 50);

      // chicken's resolution starts the change; pastry's, made meanwhile, waits for
      // it and then changes back: neither sees the other's features
      final results = await Future.wait([
        client.getStringFlag('who', defaultValue: '', context: ctx('chicken')),
        client.getStringFlag('who', defaultValue: '', context: ctx('pastry')),
      ]);
      expect(results, ['chicken', 'pastry']);
    });

    test(
      'after a rejection, the features serve only their own context',
      () async {
        final p = provider('env/key');
        await api.setProviderAndWait(p);
        final client = api.getClient('test');
        EvaluationContext ctx(String shop) =>
            EvaluationContext(attributes: {'shop': shop});

        expect(
          await client.getStringFlag(
            'who',
            defaultValue: '',
            context: ctx('pastry'),
          ),
          'pastry',
        );
        p.repository!.notify(SSEResultState.failure, null);
        await Future<void>.delayed(Duration.zero);

        final unavailable = await client.getStringEvaluationDetails(
          'who',
          defaultValue: 'kwong',
          context: ctx('chicken'),
        );
        expect(unavailable.value, 'kwong');
        expect(unavailable.errorCode, ErrorCode.PROVIDER_NOT_READY);
        // pastry's features are still held, and serve pastry
        expect(
          await client.getStringFlag(
            'who',
            defaultValue: '',
            context: ctx('pastry'),
          ),
          'pastry',
        );
        expect(transport!.headers, [
          null,
          'shop=pastry',
        ], reason: 'nothing more fetched');
      },
    );

    test(
      'a context change that times out is not ready, then waits again',
      () async {
        await api.setProviderAndWait(
          provider('env/key', waitForReady: const Duration(milliseconds: 100)),
        );
        final client = api.getClient('test');
        EvaluationContext ctx(String shop) =>
            EvaluationContext(attributes: {'shop': shop});

        expect(
          await client.getStringFlag(
            'who',
            defaultValue: '',
            context: ctx('pastry'),
          ),
          'pastry',
        );
        transport!.delay = const Duration(milliseconds: 150);

        // the previous context's value is never used
        final late = await client.getStringEvaluationDetails(
          'who',
          defaultValue: 'kwong',
          context: ctx('chicken'),
        );
        expect(late.value, 'kwong');
        expect(late.errorCode, ErrorCode.PROVIDER_NOT_READY);

        // the next resolution for chicken waits again, and the features arrive
        final again = await client.getStringEvaluationDetails(
          'who',
          defaultValue: 'kwong',
          context: ctx('chicken'),
        );
        expect(again.value, 'chicken');
        expect(again.errorCode, isNull);
        // the change was asked for once
        expect(transport!.headers, [null, 'shop=pastry', 'shop=chicken']);
      },
    );
  });

  test('a rejected key fails initialization, closing the stores', () async {
    final store = _RecordingStore([]);
    final p = provider('env/key*secret', fail: true, stores: [store]);
    final events = <ProviderLifecycleEvent>[];
    p.providerEvents.listen(events.add);

    await expectLater(
      api.setProviderAndWait(p),
      throwsA(
        isA<ProviderException>().having(
          (e) => e.code,
          'code',
          ErrorCode.PROVIDER_FATAL,
        ),
      ),
    );
    expect(events.single.type, ProviderLifecycleEventType.PROVIDER_ERROR);
    expect(store.events, ['attach env', 'close']);
  });

  group('with a transport of your own', () {
    late _OwnTransport own;

    FeatureHubProvider ownProvider(
      List<FeatureStore> stores, {
      Object? error,
      Future<void>? starting,
    }) => FeatureHubProvider(
      environment: const {},
      stores: stores,
      waitForReady: const Duration(milliseconds: 100),
      transportFactory: (target) =>
          own = _OwnTransport(target.repository, error, starting),
    );

    Matcher failsWith(ErrorCode code) =>
        throwsA(isA<ProviderException>().having((e) => e.code, 'code', code));

    Future<void> initialize(FeatureHubProvider p) =>
        p.initializeProvider(const EvaluationContext(attributes: {}));

    test('features arriving after the timeout make it ready', () async {
      final store = _RecordingStore([]);
      final arrived = Completer<void>();
      final p = ownProvider([store], starting: arrived.future);
      final events = <ProviderLifecycleEventType>[];
      p.providerEvents.listen((e) => events.add(e.type));

      await expectLater(initialize(p), failsWith(ErrorCode.GENERAL));
      expect(own.calls, ['start'], reason: 'it is not closed');
      expect(store.events, [startsWith('attach')]);
      expect(
        (await p.getBooleanFlag('flag', false)).errorCode,
        ErrorCode.PROVIDER_NOT_READY,
      );

      arrived.complete();
      await pumpEventQueue();
      expect((await p.getBooleanFlag('flag', false)).value, true);
      expect(events, [
        ProviderLifecycleEventType.PROVIDER_ERROR,
        ProviderLifecycleEventType.PROVIDER_READY,
      ]);
      await p.shutdownProvider();
      expect(own.calls.last, 'close');
      expect(store.events.last, 'close');
    });

    test('a rejection after the timeout is final', () async {
      final store = _RecordingStore([]);
      final p = ownProvider([store], starting: Completer<void>().future);
      final events = <ProviderLifecycleEvent>[];
      p.providerEvents.listen(events.add);
      await expectLater(initialize(p), failsWith(ErrorCode.GENERAL));

      own.repository.notify(SSEResultState.failure, null);
      await pumpEventQueue();
      expect(events.map((e) => e.errorCode), [
        ErrorCode.GENERAL,
        ErrorCode.PROVIDER_FATAL,
      ]);
      expect(own.calls, ['start', 'close']);
      expect(store.events, [startsWith('attach'), 'close']);
      await p.shutdownProvider();
    });

    test('initialized again after the timeout, only the new one is '
        'used', () async {
      final p = ownProvider([], starting: Completer<void>().future);
      await expectLater(initialize(p), failsWith(ErrorCode.GENERAL));
      final first = own;
      await expectLater(initialize(p), failsWith(ErrorCode.GENERAL));
      expect(own, isNot(same(first)));
      expect(first.calls, ['start', 'close']);
      expect(own.calls, ['start']);
      await p.shutdownProvider();
      expect(own.calls, ['start', 'close']);
    });

    test('a refresh that fails leaves the features held', () async {
      for (final now in [true, false]) {
        final p = FeatureHubProvider(
          environment: const {},
          transportFactory: (target) =>
              _FailingRefresh(target.repository, now: now),
        );
        await initialize(p);
        final flag = await p.getBooleanFlag('flag', false);
        expect(flag.value, true);
        expect(flag.errorCode, isNull);
        await p.shutdownProvider();
      }
    });

    test('one that cannot start fails initialization, and is closed; the '
        'provider can be initialized again', () async {
      final store = _RecordingStore([]);
      Object? error = StateError('no route to kwong');
      final p = FeatureHubProvider(
        environment: const {},
        stores: [store],
        transportFactory: (target) =>
            own = _OwnTransport(target.repository, error, null),
      );
      final events = <ProviderLifecycleEvent>[];
      p.providerEvents.listen(events.add);

      await expectLater(initialize(p), failsWith(ErrorCode.GENERAL));
      expect(events.single.type, ProviderLifecycleEventType.PROVIDER_ERROR);
      expect(events.single.errorCode, ErrorCode.GENERAL);
      expect(events.single.message, contains('no route to kwong'));
      expect(own.calls, ['start', 'close']);
      expect(store.events, [startsWith('attach'), 'close']);
      expect(p.repository, isNull);

      error = null;
      await initialize(p);
      expect(events.last.type, ProviderLifecycleEventType.PROVIDER_READY);
      expect(own.calls, ['start']);
      await p.shutdownProvider();
    });

    for (final stored in [<FeatureState>[], _bundle()]) {
      final having = stored.isEmpty
          ? 'an empty store'
          : 'a store with features';

      test('shut down while attaching $having, it never starts', () async {
        final attaching = Completer<void>();
        final store = _RecordingStore(stored, attaching.future);
        final next = _RecordingStore([]);
        final p = ownProvider([store, next]);
        final events = <ProviderLifecycleEventType>[];
        p.providerEvents.listen((e) => events.add(e.type));

        final initialized = expectLater(
          initialize(p),
          failsWith(ErrorCode.PROVIDER_FATAL),
        );
        await pumpEventQueue();
        await p.shutdownProvider();
        attaching.complete();
        await initialized;
        expect(own.calls, isNot(contains('start')));
        expect(store.connected, false);
        expect(next.events, isNot(contains(startsWith('attach'))));
        expect(events, [ProviderLifecycleEventType.PROVIDER_ERROR]);
      });

      test('shut down while starting with $having, it is closed', () async {
        final starting = Completer<void>();
        final store = _RecordingStore(stored);
        final p = ownProvider([store], starting: starting.future);
        final events = <ProviderLifecycleEventType>[];
        p.providerEvents.listen((e) => events.add(e.type));

        final initialized = expectLater(
          initialize(p),
          failsWith(ErrorCode.PROVIDER_FATAL),
        );
        await pumpEventQueue();
        await p.shutdownProvider();
        starting.complete();
        await initialized;
        expect(own.calls.last, 'close', reason: 'after it started');
        expect(own.calls, contains('started'));
        expect(store.connected, false);
        expect(events, [ProviderLifecycleEventType.PROVIDER_ERROR]);
      });
    }
  });

  test('an invalid initial context starts nothing', () async {
    final store = _RecordingStore([]);
    final p = provider('env/key', stores: [store]);
    await expectLater(
      p.initializeProvider(
        const EvaluationContext(
          attributes: {
            'nested': {'a': 1},
          },
        ),
      ),
      throwsA(
        isA<ProviderException>().having(
          (e) => e.code,
          'code',
          ErrorCode.INVALID_CONTEXT,
        ),
      ),
    );
    expect(store.events, isEmpty);
    expect(p.repository, isNull);
    expect(transport, isNull);
  });

  // conformance: one-connection
  test('initialized many times at once, it has one connection, and none once '
      'shut down', () async {
    final made = <_OwnTransport>[];
    final arrived = Completer<void>();
    final p = FeatureHubProvider(
      environment: const {},
      transportFactory: (target) {
        final own = _OwnTransport(target.repository, null, arrived.future);
        made.add(own);
        return own;
      },
    );
    final all = Future.wait([
      for (var i = 0; i < 20; i++)
        p.initializeProvider(const EvaluationContext(attributes: {})),
    ]);
    await pumpEventQueue();
    arrived.complete();
    await all;
    expect(made.single.calls, ['start', 'started']);
    expect((await p.getBooleanFlag('flag', false)).value, true);
    await p.shutdownProvider();
    expect(made.single.calls, ['start', 'started', 'close']);
  });

  // conformance: bounded-waits
  group('a server that accepts requests and never answers', () {
    late HttpServer silent;

    /// Answers 503.
    var unavailable = false;
    var answering = false;
    var requests = 0;

    setUp(() async {
      answering = unavailable = false;
      requests = 0;
      silent = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      silent.listen((request) async {
        requests++;
        if (unavailable) {
          request.response.statusCode = 503;
          return request.response.close();
        }
        if (!answering) return;
        request.response
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode([
              {
                'id': 'env',
                'features': [for (final f in _bundle()) f.toJson()],
              },
            ]),
          );
        await request.response.close();
      });
    });
    tearDown(() => silent.close(force: true));

    FeatureHubProvider polling(FeatureHubUpdateMode mode) => FeatureHubProvider(
      environment: const {},
      host: 'http://127.0.0.1:${silent.port}',
      apiKey: 'env/key*secret',
      mode: mode,
      pollInterval: const Duration(milliseconds: 20),
      waitForReady: const Duration(milliseconds: 200),
    );

    setUpAll(() => minPollingInterval = const Duration(milliseconds: 1));
    tearDownAll(() => minPollingInterval = defaultMinPollingInterval);

    for (final mode in [
      FeatureHubUpdateMode.activePolling,
      FeatureHubUpdateMode.passivePolling,
    ]) {
      test('initialization fails after waitForReady (${mode.name})', () async {
        final p = polling(mode);
        final watch = Stopwatch()..start();
        await expectLater(
          p
              .initializeProvider(const EvaluationContext(attributes: {}))
              .timeout(const Duration(seconds: 2)),
          throwsA(
            isA<ProviderException>().having(
              (e) => e.code,
              'code',
              ErrorCode.GENERAL,
            ),
          ),
        );
        expect(watch.elapsedMilliseconds, inInclusiveRange(190, 1000));
        await p.shutdownProvider();
      });
    }

    test('passive polling recovers from an outage at the start', () async {
      unavailable = answering = true;
      final p = polling(FeatureHubUpdateMode.passivePolling);
      final events = <ProviderLifecycleEventType>[];
      p.providerEvents.listen((e) => events.add(e.type));
      await expectLater(
        api.setProviderAndWait(p),
        throwsA(isA<ProviderException>()),
      );
      // (initialization's last request may still be on its way)
      await Future<void>.delayed(const Duration(milliseconds: 50));
      unavailable = false;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      // reading a flag asks for the features
      final client = api.getClient('kwong');
      expect(await client.getBooleanFlag('flag', defaultValue: false), false);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(await client.getBooleanFlag('flag', defaultValue: false), true);
      expect(events, [
        ProviderLifecycleEventType.PROVIDER_ERROR,
        ProviderLifecycleEventType.PROVIDER_READY,
      ]);
      await p.shutdownProvider();
    });

    test('a passive resolution gives the held value', () async {
      answering = true;
      final p = polling(FeatureHubUpdateMode.passivePolling);
      await p.initializeProvider(const EvaluationContext(attributes: {}));
      answering = false;
      await Future<void>.delayed(const Duration(milliseconds: 30));

      Future<(bool, int)> read() async {
        final watch = Stopwatch()..start();
        final flag = await p
            .getBooleanFlag('flag', false)
            .timeout(const Duration(seconds: 2));
        return (flag.value, watch.elapsedMilliseconds);
      }

      final (first, waited) = await read();
      expect(first, true);
      expect(waited, inInclusiveRange(150, 1000));
      // the request carries on, and has been waited for once
      final (second, again) = await read();
      expect(second, true);
      expect(again, lessThan(100));
      expect(requests, 2);
      await p.shutdownProvider();
    });
  });

  // conformance: feature-snapshot-protocol.yaml store-refuses-sent-context
  for (final sent in [true, false]) {
    test('a snapshot store ${sent ? 'refuses' : 'attaches to'} a featuresUrl '
        'with sendContext $sent', () async {
      final store = FeatureSnapshotStore();
      final p = FeatureHubProvider(
        environment: const {},
        featuresUrl: 'http://127.0.0.1:9/features',
        sendContext: sent,
        pollInterval: Duration.zero,
        waitForReady: const Duration(seconds: 1),
        stores: [store],
        transportFactory: (target) =>
            _FakeTransport(target.repository, _bundle),
      );
      await p.initializeProvider(
        const EvaluationContext(attributes: {'targetingKey': 'ling'}),
      );
      await pumpEventQueue();
      expect(store.connected, !sent);
      if (sent) {
        expect(store.featureSnapshot, throwsA(isA<FeatureSnapshotNotReady>()));
      } else {
        expect(store.featureSnapshot().snapshot.features, isNotEmpty);
      }
      await p.shutdownProvider();
    });
  }

  test('stores are told of the context the features are for', () async {
    for (final (key, sends, header) in [
      ('env/key', true, 'userkey=orm'),
      ('env/key*secret', false, null),
    ]) {
      final store = _SharedStore([]);
      final p = provider(key, stores: [store]);
      await p.initializeProvider(
        const EvaluationContext(attributes: {'targetingKey': 'orm'}),
      );
      expect(store.target!.sendsContext, sends);
      expect(store.target!.contextHeader, header);
      await p.shutdownProvider();
    }
  });

  test('resolutions before initialization are not ready', () async {
    final p = provider('env/key*secret');
    final result = await p.getBooleanFlag('flag', false);
    expect(result.value, false);
    expect(result.errorCode, ErrorCode.PROVIDER_NOT_READY);
  });

  group('against a FeatureHub Edge', () {
    late HttpServer edge;
    var hang = 0;

    setUp(() async {
      hang = 0;
      edge = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      edge.listen((request) async {
        if (hang > 0) {
          hang--;
          return; // never respond
        }
        final features = jsonEncode(_bundle().map((f) => f.toJson()).toList());
        final response = request.response;
        if (request.uri.path == '/features') {
          response.headers.contentType = ContentType.json;
          response.write('[{"id": "env", "features": $features}]');
          await response.close();
        } else {
          response.headers.contentType = ContentType('text', 'event-stream');
          response.bufferOutput = false;
          response.write('event: features\ndata: $features\n\n');
          await response.flush();
        }
      });
    });

    tearDown(() => edge.close(force: true));

    test(
      'an unanswered connection is retried after the request timeout',
      () async {
        hang = 1;
        await api.setProviderAndWait(
          FeatureHubProvider(
            environment: const {},
            host: 'http://127.0.0.1:${edge.port}',
            apiKey: 'env/key*secret',
            requestTimeout: const Duration(milliseconds: 200),
            connectTimeout: const Duration(seconds: 2),
            reconnectPolicy: const ReconnectPolicy(
              delay: Duration(milliseconds: 10),
            ),
          ),
        );
        expect(
          await api
              .getClient('test')
              .getBooleanFlag('flag', defaultValue: false),
          true,
        );
      },
    );

    for (final mode in FeatureHubUpdateMode.values) {
      test('resolves flags (${mode.name})', () async {
        await api.setProviderAndWait(
          FeatureHubProvider(
            environment: const {},
            host: 'http://127.0.0.1:${edge.port}',
            apiKey: 'env/key*secret',
            mode: mode,
            pollInterval: const Duration(seconds: 30),
          ),
        );
        final details = await api
            .getClient('test')
            .getStringEvaluationDetails(
              'colour',
              defaultValue: '',
              context: const EvaluationContext(
                attributes: {'country': 'new_zealand'},
              ),
            );
        expect(details.value, 'green');
        expect(details.variant, 'nz-users');
      });
    }
  });
}

/// A store that holds [stored] and records what it sees.
/// A shared store that is given its features by the test.
class _SharedStore extends _RecordingStore implements SharedFeatureStore {
  FeatureStoreTarget? target;

  _SharedStore(super.stored);

  @override
  Future<void> attach(FeatureStoreTarget target) {
    this.target = target;
    return super.attach(target);
  }

  void load(List<FeatureState> features) => target!.repository.notify(
    SSEResultState.features,
    features,
    source: 'test-store',
  );
}

/// A transport that throws [error], if any, when started; else it waits for
/// [starting], if given, and has features.
class _OwnTransport implements FeatureHubTransport {
  final ClientFeatureRepository repository;
  final Object? error;
  final Future<void>? starting;
  final calls = <String>[];

  _OwnTransport(this.repository, this.error, this.starting);

  @override
  Future<void> start() async {
    calls.add('start');
    if (error case final error?) throw error;
    if (starting case final starting?) {
      await starting;
      calls.add('started');
    }
    repository.notify(SSEResultState.features, _bundle());
  }

  @override
  Future<void> contextChanged() async {}

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async => calls.add('close');
}

class _FailingRefresh extends _OwnTransport {
  /// Throw at once, rather than from the future.
  final bool now;

  _FailingRefresh(ClientFeatureRepository repository, {required this.now})
    : super(repository, null, null);

  @override
  Future<void> refreshIfStale() => now
      ? throw StateError('offline in isaan')
      : Future.error(StateError('offline in isaan'));
}

class _RecordingStore implements FeatureStore {
  final List<FeatureState> stored;
  final events = <String>[];
  final updates = <RawFeatureUpdate>[];
  StreamSubscription<RawFeatureUpdate>? _sub;

  /// Attaching waits for this first, if given.
  final Future<void>? attaching;

  _RecordingStore(this.stored, [this.attaching]);

  @override
  bool get connected => _sub != null;

  @override
  Future<void> attach(FeatureStoreTarget target) async {
    events.add('attach ${target.environmentId}');
    if (attaching != null) await attaching;
    _sub = target.repository.rawFeatureUpdates.listen((u) {
      if (u.source != 'test-store') updates.add(u);
    });
    if (stored.isEmpty) return;
    target.repository.notify(
      SSEResultState.features,
      stored,
      source: 'test-store',
    );
  }

  @override
  Future<void> close() async {
    events.add('close');
    await _sub?.cancel();
    _sub = null;
  }
}

/// Turns `flag` off, and records being closed.
class _FlagOff extends ValueInterceptor {
  var closed = false;

  @override
  ValueMatch matched(String key, FeatureState? featureState) =>
      key == 'flag' ? const ValueMatch(true, false) : ValueMatch.none;

  @override
  void close() => closed = true;
}
