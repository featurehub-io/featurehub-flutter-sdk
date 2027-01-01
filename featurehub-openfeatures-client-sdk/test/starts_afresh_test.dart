// A provider whose source stopped for good is ready again once another
// connection has replaced that one and its features have arrived
// (featurehub-protocol.yaml transport.replaced_connection.starts_afresh;
// conformance replaced-connection-starts-afresh).
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart' show SSEResultState;
import 'package:featurehub_openfeatures_client_sdk/featurehub_openfeatures_client_sdk.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    show
        ClientFeatureRepository,
        FeatureHubConnection,
        FeatureHubTransport,
        FeatureHubTransportTarget,
        FeatureStore,
        FeatureStoreTarget,
        Readyness;
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart';
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';
import 'package:test/test.dart';

const _wait = Duration(seconds: 5);

/// One user, whose plan changes.
EvaluationContext _plan(String plan) =>
    EvaluationContext(targetingKey: 'ling', attributes: {'plan': plan});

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
          addTearDown(provider.shutdown);
          final events = <Object>[];
          provider.events.listen((e) => events.add(e.type));
          Future<Object?> read(String plan) async {
            final result = provider.resolveStringValue(
              'tofu',
              'uni',
              _plan(plan),
            );
            return result.errorCode ?? result.value;
          }

          if (status == 236) statuses = [236];
          await provider.initialize(_plan('free'));
          if (status == 403) {
            // (a request of its own is rejected)
            provider.repository!.notify(SSEResultState.failure, null);
          }
          await pumpEventQueue();
          expect(events.last, ProviderEventType.stale);
          expect(await read('free'), 'free');
          if (changed) {
            await provider.onContextChanged(_plan('free'), _plan('paid'));
            expect(await read('paid'), ErrorCode.providerNotReady);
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
            expect(events, isNot(contains(ProviderEventType.ready)));
            expect(
              await read(plan),
              changed ? ErrorCode.providerNotReady : 'free',
            );
            expect(contexts, hasLength(2));
            return;
          }
          expect(
            events.where((e) => e == ProviderEventType.ready),
            hasLength(1),
          );
          expect(events, isNot(contains(ProviderEventType.stale)));
          expect(await read(plan), plan);
          await provider.onContextChanged(_plan(plan), _plan('gold'));
          expect(await read('gold'), 'gold');
          expect(contexts.skip(2), ['plan=gold,userkey=ling']);

          // and stale again if that one stops too
          events.clear();
          provider.repository!.markEnvironmentStale();
          await pumpEventQueue();
          expect(events, [ProviderEventType.stale]);
          expect(await read('gold'), 'gold');
        });
      }
    }
  }

  // polling_transport.context_changed.initialised_again
  for (final stored in [false, true]) {
    test('initialised again with a client-evaluated key and an interval of 0, '
        'it asks once more until a request has succeeded'
        '${stored ? ', with a store\'s features' : ''}', () async {
      final provider = FeatureHubProvider(
        host: 'http://127.0.0.1:${server.port}',
        apiKey: 'default/env/key*x',
        mode: FeatureHubUpdateMode.passivePolling,
        pollInterval: Duration.zero,
        stores: [if (stored) _Stored()],
      );
      addTearDown(provider.shutdown);
      statuses = [503, 503];
      for (final requests in [1, 2, 3, 3]) {
        await provider.initialize(_plan('free'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(contexts, hasLength(requests));
      }
      expect(
        provider.resolveStringValue('tofu', 'the default', _plan('free')).value,
        'null',
      );
    });
  }

  test('a listener told that the plan is changing changes it again: the older '
      'one is not asked for after it, nor used', () async {
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key',
      mode: FeatureHubUpdateMode.passivePolling,
    );
    addTearDown(provider.shutdown);
    await provider.initialize(_plan('free'));
    await pumpEventQueue();
    Future<void>? again;
    provider.repository!.readynessStream
        .where((r) => r == Readyness.Stale)
        .listen((_) {
          again ??= provider.onContextChanged(_plan('paid'), _plan('gold'));
        });
    await provider.onContextChanged(_plan('free'), _plan('paid'));
    await again!;
    await pumpEventQueue();
    expect(contexts.last, 'plan=gold,userkey=ling');
    expect(
      provider.resolveStringValue('tofu', 'the default', _plan('gold')).value,
      'gold',
    );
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
          addTearDown(provider.shutdown);
          final events = <Object?>[];
          provider.events.listen((e) => events.add(e.errorCode ?? e.type));
          Future<Object?> read() async =>
              provider.resolveStringValue('tofu', 'uni', _plan('free')).value;

          statuses = late ? [503, 503, 503, 503, 503] : [403];
          await provider.initialize(_plan('free'));
          if (late) {
            expect(events, [ErrorCode.general]);
            events.clear();
            provider.repository!.notify(SSEResultState.failure, null);
          }
          await pumpEventQueue();
          expect(events, [ErrorCode.providerFatal]);
          events.clear();

          statuses = switch (next) {
            'a 503 first' => [503],
            'a 403' => [403],
            _ => [],
          };
          final repository = provider.repository!;
          final second = connect(repository);
          await pumpEventQueue();
          expect(events, [ErrorCode.general]);
          await second.startAndWait(const Duration(milliseconds: 50));
          if (next == 'a 503 first') {
            await Future<void>.delayed(interval * 1.5);
            await read();
            await Future<void>.delayed(interval);
          }
          await pumpEventQueue();
          if (next == 'a 403') {
            expect(events, [ErrorCode.general, ErrorCode.providerFatal]);
            // and again
            connect(repository);
            await pumpEventQueue();
            expect(events.last, ErrorCode.general);
            return;
          }
          expect(events, [ErrorCode.general, ProviderEventType.ready]);
          expect(await read(), 'free');

          // the provider closes it
          await provider.shutdown();
          expect(FeatureHubConnection.openFor(repository), isNull);
        },
      );
    }
  }

  test('a plan changed while it is rejected is what its next connection asks '
      'for', () async {
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key',
      mode: FeatureHubUpdateMode.passivePolling,
    );
    addTearDown(provider.shutdown);
    statuses = [403];
    await provider.initialize(_plan('free'));
    await provider.onContextChanged(_plan('free'), _plan('paid'));
    expect(contexts, hasLength(1));
    final second = FeatureHubConnection(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key',
      mode: FeatureHubUpdateMode.passivePolling,
      repository: provider.repository,
    );
    await second.startAndWait(_wait);
    await pumpEventQueue();
    expect(contexts.skip(1), ['plan=paid,userkey=ling']);
    expect(
      provider.resolveStringValue('tofu', 'uni', _plan('paid')).value,
      'paid',
    );
  });

  test('through OpenFeature, flags resolve once a rejected connection is '
      'replaced', () async {
    final api = OpenFeatureAPI.instance;
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key',
      mode: FeatureHubUpdateMode.passivePolling,
    );
    addTearDown(provider.shutdown);
    await api.setEvaluationContextAndWait(_plan('free'));
    statuses = [403];
    await api.setProviderAndWait(provider).catchError((_) {});
    final client = api.getClient();
    expect(client.getStringDetails('tofu', 'uni').value, 'uni');
    final second = FeatureHubConnection(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key',
      mode: FeatureHubUpdateMode.passivePolling,
      repository: provider.repository,
    );
    await second.startAndWait(_wait);
    await pumpEventQueue();
    expect(client.getStringDetails('tofu', 'uni').value, 'free');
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
      await provider.initialize(_plan('free'));
      final events = <Object?>[];
      provider.events.listen((e) => events.add(e.type));
      await provider.shutdown();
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

  // polling_transport.context_changed.same_context
  for (final own in [false, true]) {
    test('with a store\'s features, the same context given again asks once '
        'more after the first request failed '
        '(${own ? 'an application\'s own' : 'an interval of 0'})', () async {
      final transport = _FailsFirst();
      final provider = FeatureHubProvider(
        host: own ? null : 'http://127.0.0.1:${server.port}',
        apiKey: own ? null : 'default/env/key',
        mode: FeatureHubUpdateMode.passivePolling,
        pollInterval: Duration.zero,
        sendContext: true,
        stores: [_Stored()],
        transportFactory: own ? (target) => transport..target = target : null,
      );
      addTearDown(provider.shutdown);
      int asked() => own ? transport.asked : contexts.length;
      String? read() => provider.repository?.getString('tofu');
      statuses = [503];
      await provider.initialize(_plan('paid'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(asked(), 1);
      expect(read(), 'stored');
      expect(provider.repository!.readyness, Readyness.Ready);

      final again = provider.onContextChanged(_plan('paid'), _plan('paid'));
      expect(read(), 'stored');
      await again;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(asked(), 2);
      expect(read(), 'paid');
      await provider.onContextChanged(_plan('paid'), _plan('paid'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(asked(), 2);
    });
  }
}

/// A store that has a feature for the user's context.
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

/// An application's own transport, whose first request fails.
class _FailsFirst implements FeatureHubTransport {
  late FeatureHubTransportTarget target;
  int asked = 0;

  @override
  Future<void> start() async {
    asked++;
    throw StateError('chago');
  }

  @override
  Future<void> contextChanged() async {
    asked++;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    target.receiver(forContext: target.contextHeader).notify(
      SSEResultState.features,
      [
        {
          'id': '1',
          'key': 'tofu',
          'version': 1,
          'type': 'STRING',
          'value': target.contextAttributes['plan']!.single,
        },
      ],
    );
  }

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}
