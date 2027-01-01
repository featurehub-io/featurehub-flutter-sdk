// A provider whose source stopped for good is ready again once another
// connection has replaced that one and its features have arrived
// (featurehub-protocol.yaml transport.replaced_connection.starts_afresh;
// conformance replaced-connection-starts-afresh).
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart' show SSEResultState;
import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    show
        ClientFeatureRepository,
        FeatureHubConnection,
        FeatureStore,
        FeatureStoreTarget,
        Readyness;
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart';
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:openfeature_dart_server_sdk/feature_provider.dart';
import 'package:openfeature_dart_server_sdk/open_feature_api.dart';
import 'package:openfeature_dart_server_sdk/provider_lifecycle.dart';
import 'package:test/test.dart';

const _wait = Duration(seconds: 5);

/// One user, whose plan changes.
EvaluationContext _plan(String plan) =>
    EvaluationContext(attributes: {'targetingKey': 'ling', 'plan': plan});

void main() {
  late List<String?> contexts;
  late List<int> statuses;
  late HttpServer server;

  setUp(() async {
    contexts = [];
    statuses = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      final context = request.headers.value('x-featurehub');
      contexts.add(context);
      request.response.statusCode = statuses.isEmpty
          ? 200
          : statuses.removeAt(0);
      request.response.write(
        jsonEncode([
          {
            'id': 'env',
            'features': [
              {
                'id': '1',
                'key': 'tofu',
                'version': 1,
                'type': 'STRING',
                'value':
                    '${RegExp('plan=([a-z]*)').firstMatch('$context')?[1]}',
              },
            ],
          },
        ]),
      );
      request.response.close();
    });
  });

  for (final status in [403, 236]) {
    for (final changed in [false, true]) {
      for (final fails in [false, true]) {
        test('stopped by a $status, it is ready again with another connection'
            '${changed ? ', for a plan changed since' : ''}'
            '${fails ? ', unless that is rejected' : ''}', () async {
          const interval = Duration(minutes: 1);
          FeatureHubConnection connect([FeatureHubProvider? provider]) =>
              FeatureHubConnection(
                host: 'http://127.0.0.1:${server.port}',
                apiKey: 'default/env/key',
                repository: provider?.repository,
                mode: FeatureHubUpdateMode.passivePolling,
                pollInterval: interval,
              );
          final provider = FeatureHubProvider(
            host: 'http://127.0.0.1:${server.port}',
            apiKey: 'default/env/key',
            mode: FeatureHubUpdateMode.passivePolling,
            pollInterval: interval,
            connectionFactory: (_) => connect(),
          );
          addTearDown(provider.shutdownProvider);
          final events = <Object>[];
          provider.providerEvents.listen((e) => events.add(e.type));
          Future<Object?> read(String plan) async {
            final result = await provider.getStringFlag(
              'tofu',
              'uni',
              context: {'targetingKey': 'ling', 'plan': plan},
            );
            return result.errorCode ?? result.value;
          }

          if (status == 236) statuses = [236];
          await provider.initializeProvider(_plan('free'));
          if (status == 403) {
            // (a request of its own is rejected)
            provider.repository!.notify(SSEResultState.failure, null);
          }
          await pumpEventQueue();
          expect(events.last, ProviderLifecycleEventType.PROVIDER_STALE);
          expect(await read('free'), 'free');
          if (changed) {
            expect(await read('paid'), ErrorCode.PROVIDER_NOT_READY);
          }
          expect(contexts, hasLength(1));
          events.clear();

          if (fails) statuses = [403];
          final plan = changed ? 'paid' : 'free';
          final second = connect(provider);
          // (the features held are the user's own, unless the plan changed)
          if (!changed) expect(await read('free'), 'free');
          await second.startAndWait(_wait);
          await pumpEventQueue();
          expect(contexts.skip(1), ['plan=$plan,userkey=ling']);
          if (fails) {
            expect(provider.repository!.readyness, Readyness.Stale);
            expect(
              events,
              isNot(contains(ProviderLifecycleEventType.PROVIDER_READY)),
            );
            expect(
              await read(plan),
              changed ? ErrorCode.PROVIDER_NOT_READY : 'free',
            );
            expect(contexts, hasLength(2));
            return;
          }
          expect(
            events.where((e) => e == ProviderLifecycleEventType.PROVIDER_READY),
            hasLength(1),
          );
          expect(
            events,
            isNot(contains(ProviderLifecycleEventType.PROVIDER_STALE)),
          );
          expect(await read(plan), plan);

          expect(await read('gold'), 'gold');
          expect(contexts.skip(2), ['plan=gold,userkey=ling']);

          // and stale again if that one stops too
          events.clear();
          provider.repository!.markEnvironmentStale();
          await pumpEventQueue();
          expect(events, [ProviderLifecycleEventType.PROVIDER_STALE]);
          expect(await read('gold'), 'gold');
        });
      }
    }
  }

  test('a client-evaluated key with an interval of 0 asks again when it is '
      'initialised again after its request failed, and not once it is '
      'ready', () async {
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key*x',
      mode: FeatureHubUpdateMode.passivePolling,
      pollInterval: Duration.zero,
    );
    addTearDown(provider.shutdownProvider);
    statuses = [503];
    await provider.initializeProvider(_plan('free')).catchError((_) {});
    expect(contexts, hasLength(1));
    await provider.initializeProvider(_plan('free'));
    expect(contexts, hasLength(2));
    expect(provider.repository!.readyness, Readyness.Ready);
    await provider.initializeProvider(_plan('free'));
    expect(contexts, hasLength(2));
  });

  // polling_transport.context_changed.initialised_again
  for (final context in [
    const EvaluationContext(attributes: {}),
    _plan('free'),
    _plan('paid'),
  ]) {
    test('a server-evaluated key with an interval of 0, whose replacement\'s '
        'first request failed, asks once more when it is initialised again with '
        '${context.attributes}', () async {
      FeatureHubConnection connect([ClientFeatureRepository? repository]) =>
          FeatureHubConnection(
            host: 'http://127.0.0.1:${server.port}',
            apiKey: 'default/env/key',
            repository: repository,
            mode: FeatureHubUpdateMode.passivePolling,
            pollInterval: Duration.zero,
          );
      final provider = FeatureHubProvider(
        host: 'http://127.0.0.1:${server.port}',
        apiKey: 'default/env/key',
        mode: FeatureHubUpdateMode.passivePolling,
        pollInterval: Duration.zero,
        connectionFactory: (_) => connect(),
      );
      addTearDown(provider.shutdownProvider);
      await provider.initializeProvider(_plan('free'));
      // (one has succeeded: nothing is asked)
      await provider.initializeProvider(context);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(contexts, hasLength(1));
      statuses = [503];
      await connect(provider.repository).startAndWait(_wait);
      // (with features in use, nothing waits for the request)
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(contexts, hasLength(2));
      for (var i = 0; i < 2; i++) {
        await provider.initializeProvider(context);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(contexts, List.filled(3, 'plan=free,userkey=ling'));
      }
      expect(provider.repository!.readyness, Readyness.Ready);
      expect(provider.repository!.evaluate('tofu').value, 'free');
    });
  }

  test('initialised again while running with a store\'s features, an interval '
      'of 0 and a client-evaluated key: it asks once more until a request has '
      'succeeded', () async {
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key*x',
      mode: FeatureHubUpdateMode.passivePolling,
      pollInterval: Duration.zero,
      stores: [_Stored()],
    );
    addTearDown(provider.shutdownProvider);
    statuses = [503, 503];
    for (final requests in [1, 2, 3, 3]) {
      await provider.initializeProvider(_plan('free'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(contexts, hasLength(requests));
    }
  });

  // providers.events: rejected before any features, then replaced
  for (final late in [false, true]) {
    for (final next in ['features', 'a 503 first', 'a 403', 'held back']) {
      test(
        'rejected before any features${late ? ', once it has timed out' : ''}'
        ', it is only in error once replaced, by one with $next',
        () async {
          const interval = Duration(milliseconds: 100);
          enablePollingTestMode();
          FeatureHubConnection connect([ClientFeatureRepository? repository]) =>
              FeatureHubConnection(
                host: 'http://127.0.0.1:${server.port}',
                apiKey: 'default/env/key',
                repository: repository,
                mode: FeatureHubUpdateMode.passivePolling,
                pollInterval: interval,
              );
          final provider = FeatureHubProvider(
            host: 'http://127.0.0.1:${server.port}',
            apiKey: 'default/env/key',
            mode: FeatureHubUpdateMode.passivePolling,
            pollInterval: interval,
            waitForReady: const Duration(milliseconds: 250),
            catchAndReleaseMode: next == 'held back',
            connectionFactory: (_) => connect(),
          );
          addTearDown(provider.shutdownProvider);
          final events = <Object?>[];
          provider.providerEvents.listen(
            (e) => events.add(e.errorCode ?? e.type),
          );
          Future<Object?> read() async => (await provider.getStringFlag(
            'tofu',
            'uni',
            context: {'targetingKey': 'ling', 'plan': 'free'},
          )).value;

          statuses = late ? [503, 503, 503, 503, 503] : [403];
          await provider.initializeProvider(_plan('free')).catchError((_) {});
          if (late) {
            expect(events, [ErrorCode.GENERAL]);
            events.clear();
            provider.repository!.notify(SSEResultState.failure, null);
          }
          await pumpEventQueue();
          expect(events, [ErrorCode.PROVIDER_FATAL]);
          events.clear();

          statuses = switch (next) {
            'a 503 first' => [503],
            'a 403' => [403],
            _ => [],
          };
          final repository = provider.repository!;
          final second = connect(repository);
          await pumpEventQueue();
          expect(events, [ErrorCode.GENERAL]);
          await second.startAndWait(const Duration(milliseconds: 50));
          if (next == 'a 503 first') {
            await Future<void>.delayed(interval * 1.5);
            await read();
            await Future<void>.delayed(interval);
          }
          await pumpEventQueue();
          if (next == 'a 403') {
            expect(events, [ErrorCode.GENERAL, ErrorCode.PROVIDER_FATAL]);
            // and again
            connect(repository);
            await pumpEventQueue();
            expect(events.last, ErrorCode.GENERAL);
            return;
          }
          expect(events, [
            ErrorCode.GENERAL,
            ProviderLifecycleEventType.PROVIDER_READY,
          ]);
          expect(await read(), 'free');

          // the provider closes it
          await provider.shutdownProvider();
          expect(FeatureHubConnection.openFor(repository), isNull);
        },
      );
    }
  }

  test('through OpenFeature, flags resolve once a rejected connection is '
      'replaced', () async {
    await OpenFeatureAPI.resetInstance();
    addTearDown(OpenFeatureAPI.resetInstance);
    final api = OpenFeatureAPI();
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key',
      mode: FeatureHubUpdateMode.passivePolling,
      pollInterval: const Duration(minutes: 1),
    );
    addTearDown(provider.shutdownProvider);
    api.setGlobalContext(
      OpenFeatureEvaluationContext({'targetingKey': 'ling', 'plan': 'free'}),
    );
    statuses = [403];
    await api.setProviderAndWait(provider).catchError((_) {});
    final client = api.getClient('fwend');
    Future<Object?> read() async =>
        client.getStringFlag('tofu', defaultValue: 'uni');
    expect(await read(), 'uni');
    // the next connection's first request fails, and a flag read asks again
    enablePollingTestMode();
    statuses = [503];
    final second = FeatureHubConnection(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key',
      mode: FeatureHubUpdateMode.passivePolling,
      pollInterval: const Duration(milliseconds: 50),
      repository: provider.repository,
    );
    await second.start();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await read();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await read(), 'free');
  });

  test(
    'shut down, a provider that was rejected reports nothing more',
    () async {
      late ClientFeatureRepository repository;
      final provider = FeatureHubProvider(
        connectionFactory: (_) {
          final made = FeatureHubConnection(
            host: 'http://127.0.0.1:${server.port}',
            apiKey: 'default/env/key',
            mode: FeatureHubUpdateMode.passivePolling,
          );
          repository = made.repository;
          return made;
        },
        host: 'http://127.0.0.1:${server.port}',
        apiKey: 'default/env/key',
      );
      statuses = [403];
      await provider.initializeProvider(_plan('free')).catchError((_) {});
      final events = <Object?>[];
      provider.providerEvents.listen((e) => events.add(e.type));
      await provider.shutdownProvider();
      final second = FeatureHubConnection(
        host: 'http://127.0.0.1:${server.port}',
        apiKey: 'default/env/key',
        mode: FeatureHubUpdateMode.passivePolling,
        repository: repository,
      );
      addTearDown(second.close);
      await second.startAndWait(_wait);
      await pumpEventQueue();
      expect(events, isEmpty);
      expect(FeatureHubConnection.openFor(repository), second);
    },
  );
}

class _Stored implements FeatureStore {
  @override
  bool get connected => true;

  @override
  Future<void> attach(FeatureStoreTarget target) async =>
      target.repository.notify(SSEResultState.features, [
        {
          'id': '1',
          'key': 'tofu',
          'version': 0,
          'type': 'STRING',
          'value': 'stored',
        },
      ], source: 'fiona-store');

  @override
  Future<void> close() async {}
}
