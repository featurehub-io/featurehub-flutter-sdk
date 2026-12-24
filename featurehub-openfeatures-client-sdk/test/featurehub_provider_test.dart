import 'dart:async';

import 'package:dio/dio.dart';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_client_sdk/featurehub_openfeatures_client_sdk.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    as fh;
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  final api = OpenFeatureAPI.instance;
  FakeTransport? transport;

  FeatureHubProvider provider(
    String apiKey, {
    bool fail = false,
    bool catchAndReleaseMode = false,
    List<fh.FeatureStore> stores = const [],
    List<fh.ValueInterceptor> interceptors = const [],
    Duration waitForReady = const Duration(seconds: 2),
  }) => FeatureHubProvider(
    catchAndReleaseMode: catchAndReleaseMode,
    stores: stores,
    interceptors: interceptors,
    host: 'http://localhost',
    apiKey: apiKey,
    mode: fh.FeatureHubUpdateMode.streaming,
    waitForReady: waitForReady,
    connectionFactory: (p) {
      final repository = fh.ClientFeatureRepository();
      transport = FakeTransport(repository, bundle, fail: fail);
      return fh.FeatureHubConnection(
        host: p.host,
        apiKey: p.apiKey,
        repository: repository,
        transport: transport,
      );
    },
  );

  setUp(() => transport = null);
  tearDown(api.shutdown);

  test('requires a host and api key', () {
    expect(
      () => FeatureHubProvider(host: 'http://x', apiKey: ''),
      throwsArgumentError,
    );
    expect(() => FeatureHubProvider(apiKey: 'env/key'), throwsArgumentError);
  });

  test('a poll interval is 0 (poll once) or at least 5 seconds', () {
    for (final bad in [
      const Duration(seconds: -1),
      const Duration(seconds: 4),
    ]) {
      expect(
        () => FeatureHubProvider(
          host: 'http://x',
          apiKey: 'env/key',
          mode: FeatureHubUpdateMode.passivePolling,
          pollInterval: bad,
        ),
        throwsArgumentError,
        reason: '$bad',
      );
    }
    for (final good in [Duration.zero, const Duration(seconds: 5)]) {
      FeatureHubProvider(
        featuresUrl: 'https://my.app/features',
        pollInterval: good,
      );
    }
    // streaming does not poll
    FeatureHubProvider(
      host: 'http://x',
      apiKey: 'env/key',
      mode: fh.FeatureHubUpdateMode.streaming,
      pollInterval: const Duration(seconds: 1),
    );
  });

  // conformance: client-default-mode
  test('polls passively by default, for any key', () {
    for (final key in ['lingling/kwong', 'lingling/kwong*chicken']) {
      final p = FeatureHubProvider(host: 'http://x', apiKey: key);
      expect(p.mode, fh.FeatureHubUpdateMode.passivePolling, reason: key);
      expect(p.pollInterval, const Duration(seconds: 30), reason: key);
    }
    for (final mode in fh.FeatureHubUpdateMode.values) {
      expect(
        FeatureHubProvider(
          host: 'http://x',
          apiKey: 'lingling/kwong',
          mode: mode,
        ).mode,
        mode,
      );
    }
  });

  test('without a host and api key, requires a featuresUrl or stores', () {
    expect(() => FeatureHubProvider(), throwsArgumentError);
    expect(
      () => FeatureHubProvider(
        featuresUrl: 'https://my.app/features',
        host: 'http://x',
        apiKey: 'env/key',
      ),
      throwsArgumentError,
    );
    expect(
      () => FeatureHubProvider(
        featuresUrl: 'https://my.app/features',
        mode: FeatureHubUpdateMode.streaming,
      ),
      throwsArgumentError,
    );
    final fromServer = FeatureHubProvider(
      featuresUrl: 'https://my.app/features',
    );
    expect(fromServer.mode, FeatureHubUpdateMode.passivePolling);
    expect(fromServer.clientEvaluated, false);
    expect(
      FeatureHubProvider(
        featuresUrl: 'https://my.app/features',
        sendContext: false,
      ).clientEvaluated,
      true,
    );
    final p = FeatureHubProvider(stores: [_RecordingStore([])]);
    expect(p.connectsToFeatureHub, false);
    expect(p.clientEvaluated, true);
  });

  // conformance: provider-initialisation-outcomes
  test('Stale at the deadline without the source stopping is a timeout, '
      'not fatal', () async {
    final p = FeatureHubProvider(
      transportFactory: (target) => _WhoTransport(target, changing: true),
      waitForReady: const Duration(milliseconds: 100),
    );
    final events = <ProviderEvent>[];
    final sub = p.events.listen(events.add);
    await p.initialize(EvaluationContext(attributes: {'shop': 'kornaphat'}));
    await Future<void>.delayed(Duration.zero);
    expect(events.map((e) => e.type), [ProviderEventType.error]);
    expect(events.single.errorCode, ErrorCode.general);
    await sub.cancel();
  });

  // conformance: provider-stale-on-first-response
  test(
    'a stale environment is ready, then stale, and keeps resolving',
    () async {
      await api.setEvaluationContextAndWait(
        EvaluationContext(attributes: {'shop': 'lingling'}),
      );
      final p = FeatureHubProvider(
        transportFactory: (target) => _WhoTransport(target, stale: true),
      );
      final events = <ProviderEventType>[];
      final sub = p.events.listen((e) => events.add(e.type));
      await api.setProviderAndWait(p);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(events, [ProviderEventType.ready, ProviderEventType.stale]);
      final details = api.getClient().getStringDetails('who', '');
      expect(details.value, 'lingling');
      expect(details.errorCode, isNull);
      await sub.cancel();
    },
  );

  test('a transport of your own, given the headers and clients', () async {
    await api.setEvaluationContextAndWait(
      EvaluationContext(attributes: {'shop': 'pastry'}),
    );
    final dio = Dio();
    fh.FeatureHubTransportTarget? given;
    final p = FeatureHubProvider(
      headers: {'proxy-authorization': 'Basic abc'},
      dio: dio,
      transportFactory: (target) {
        given = target;
        return _WhoTransport(target);
      },
    );
    expect(p.clientEvaluated, false, reason: 'the context is sent');
    await api.setProviderAndWait(p);
    expect(given!.headers, {'proxy-authorization': 'Basic abc'});
    expect(given!.dio, same(dio));
    expect(given!.sendsContext, true);

    final client = api.getClient();
    expect(client.getStringValue('who', ''), 'pastry');

    final events = <ProviderEventType>[];
    final sub = p.events.listen((e) => events.add(e.type));
    await api.setEvaluationContextAndWait(
      EvaluationContext(attributes: {'shop': 'chicken'}),
    );
    expect(client.getStringValue('who', ''), 'chicken');
    expect(events, [
      ProviderEventType.reconciling,
      ProviderEventType.contextChanged,
    ]);
    await sub.cancel();
  });

  group('client-evaluated key', () {
    late FeatureHubProvider p;

    setUp(() async {
      p = provider('env/key*secret');
      await api.setProviderAndWait(p);
    });

    test('resolves every type synchronously', () {
      final client = api.getClient();
      expect(client.getBooleanValue('flag', false), true);
      expect(client.getStringValue('colour', ''), 'blue');
      expect(client.getIntegerValue('limit', 0), 10);
      expect(client.getDoubleValue('rate', 0), 0.25);
      expect(client.getStructureValue('config', const {}), {'retries': 3});
    });

    test('evaluates strategies against the current context', () async {
      final client = api.getClient();
      await api.setEvaluationContextAndWait(
        EvaluationContext(
          targetingKey: 'u1',
          attributes: {'country': 'new_zealand'},
        ),
      );
      final details = client.getStringDetails('colour', '');
      expect(details.value, 'green');
      expect(details.reason, 'TARGETING_MATCH');
      expect(details.variant, 'nz-users');
      expect(details.flagMetadata['featureVersion'], 2);

      await api.setEvaluationContextAndWait(
        EvaluationContext(attributes: {'country': 'australia'}),
      );
      expect(client.getStringDetails('colour', '').reason, 'STATIC');
      expect(transport!.headers, hasLength(1), reason: 'no refetch');
    });

    test('errors', () {
      final client = api.getClient();
      expect(
        client.getBooleanDetails('missing', true).errorCode,
        ErrorCode.flagNotFound,
      );
      expect(
        client.getBooleanDetails('colour', false).errorCode,
        ErrorCode.typeMismatch,
      );
      expect(
        client.getIntegerDetails('rate', 0).errorCode,
        ErrorCode.typeMismatch,
      );
      final empty = client.getStringDetails('empty', 'd');
      expect(empty.value, 'd');
      expect(empty.reason, 'DISABLED');
    });

    test('announces changed flags', () async {
      final events = <ProviderEvent>[];
      final sub = p.events.listen(events.add);

      p.repository!.notify(SSEResultState.feature, {
        'id': 'f-flag',
        'key': 'flag',
        'version': 2,
        'type': 'BOOLEAN',
        'value': false,
        'l': false,
      });
      await Future<void>.delayed(Duration.zero);

      expect(events.single.type, ProviderEventType.configurationChanged);
      expect(events.single.flagsChanged, ['flag']);
      expect(api.getClient().getBooleanValue('flag', true), false);
      await sub.cancel();
    });

    test('a lost connection is not stale', () async {
      final events = <ProviderEventType>[];
      final sub = p.events.listen((e) => events.add(e.type));

      p.repository!.notify(SSEResultState.bye, null);
      p.repository!.notify(SSEResultState.features, bundle());
      await Future<void>.delayed(Duration.zero);

      expect(events, isEmpty);
      await sub.cancel();
    });

    test('a rejection after features is stale, and keeps resolving', () async {
      final events = <ProviderEvent>[];
      final sub = p.events.listen(events.add);

      p.repository!.notify(SSEResultState.failure, null);
      await Future<void>.delayed(Duration.zero);

      expect(events.map((e) => e.type), [ProviderEventType.stale]);
      expect(events.single.message, contains('will not be updated again'));
      final details = api.getClient().getStringDetails('colour', '');
      expect(details.value, isNotEmpty);
      expect(details.errorCode, isNull);

      // a context change keeps the last features
      final changes = <ProviderEventType>[];
      final changeSub = p.events.listen((e) => changes.add(e.type));
      await api.setEvaluationContextAndWait(
        EvaluationContext(attributes: {'shop': 'kornaphat'}),
      );
      expect(changes, [ProviderEventType.contextChanged]);
      await sub.cancel();
      await changeSub.cancel();
    });

    test('shutdown closes the connection', () async {
      await api.shutdown();
      expect(transport!.closed, true);
    });

    test('once shut down, it cannot be initialized again', () async {
      await api.shutdown();
      final first = transport;
      final events = <ProviderEvent>[];
      final sub = p.events.listen(events.add);

      await p.initialize(EvaluationContext(attributes: {'shop': 'pastry'}));
      await Future<void>.delayed(Duration.zero);
      expect(identical(transport, first), true, reason: 'nothing started');
      expect(events.map((e) => e.type), [ProviderEventType.error]);
      expect(events.single.errorCode, ErrorCode.providerFatal);
      expect(events.single.message, contains('create a new one'));
      await sub.cancel();
    });
  });

  test('catch and release can be switched on at creation', () async {
    final p = provider('env/key*secret', catchAndReleaseMode: true);
    final events = <ProviderEvent>[];
    p.events.listen(events.add);

    await api.setProviderAndWait(p);
    final client = api.getClient();
    expect(client.getBooleanValue('flag', false), true);

    p.repository!.notify(SSEResultState.feature, {
      'id': 'f-flag',
      'key': 'flag',
      'version': 2,
      'type': 'BOOLEAN',
      'value': false,
      'l': false,
    });
    await Future<void>.delayed(Duration.zero);
    expect(client.getBooleanValue('flag', true), true, reason: 'held back');
    expect(events.map((e) => e.type), [ProviderEventType.ready]);

    await p.release();
    await Future<void>.delayed(Duration.zero);
    expect(client.getBooleanValue('flag', true), false);
    expect(events.last.type, ProviderEventType.configurationChanged);
    expect(events.last.flagsChanged, ['flag']);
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
    final p = provider('default/env-1/key*secret', stores: [store]);
    await api.setProviderAndWait(p);
    await Future<void>.delayed(Duration.zero);

    // FeatureHub's features replace the stored ones, and the store sees them
    expect(api.getClient().getBooleanValue('flag', false), true);
    expect(store.updates.single, isA<fh.FeaturesReceived>());
    expect(store.updates.single.source, fh.featureHubEdgeSource);

    await api.shutdown();
    expect(store.events, ['attach env-1', 'close']);
  });

  test('interceptors override values, and are closed', () async {
    final interceptor = _FlagOff();
    final p = provider('default/env-1/key*secret', interceptors: [interceptor]);
    await api.setProviderAndWait(p);
    await Future<void>.delayed(Duration.zero);

    // FeatureHub has flag on; the interceptor turns it off
    expect(api.getClient().getBooleanValue('flag', true), false);
    expect(p.repository!.evaluate('flag').intercepted, true);

    await api.shutdown();
    expect(interceptor.closed, true);
  });

  group('server-evaluated key', () {
    test('fetches the bundle for each new context', () async {
      await api.setEvaluationContextAndWait(
        EvaluationContext(attributes: {'shop': 'pastry'}),
      );
      final p = provider('env/key');
      await api.setProviderAndWait(p);
      final client = api.getClient();
      expect(client.getStringValue('who', ''), 'pastry');

      final events = <ProviderEventType>[];
      final sub = p.events.listen((e) => events.add(e.type));
      await api.setEvaluationContextAndWait(
        EvaluationContext(attributes: {'shop': 'chicken'}),
      );
      expect(client.getStringValue('who', ''), 'chicken');

      // the strategy the server applied is reported as the variant
      final details = client.getStringDetails('who', '');
      expect(details.reason, 'TARGETING_MATCH');
      expect(details.variant, 'by-user');
      expect(events, [
        ProviderEventType.reconciling,
        ProviderEventType.contextChanged,
      ]);
      expect(transport!.headers, ['shop=pastry', 'shop=chicken']);
      await sub.cancel();
    });

    test(
      'after a rejection, the last features serve only their own context',
      () async {
        await api.setEvaluationContextAndWait(
          EvaluationContext(attributes: {'shop': 'pastry'}),
        );
        final p = provider('env/key');
        await api.setProviderAndWait(p);
        p.repository!.notify(SSEResultState.failure, null);
        await Future<void>.delayed(Duration.zero);

        final events = <ProviderEventType>[];
        final sub = p.events.listen((e) => events.add(e.type));
        final watch = Stopwatch()..start();
        await api.setEvaluationContextAndWait(
          EvaluationContext(attributes: {'shop': 'chicken'}),
        );
        expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
        expect(events, [ProviderEventType.contextChanged]);
        expect(transport!.headers, ['shop=pastry'], reason: 'nothing fetched');

        // chicken's features cannot be fetched: never pastry's in their place
        final unavailable = api.getClient().getStringDetails('who', 'kwong');
        expect(unavailable.value, 'kwong');
        expect(unavailable.errorCode, ErrorCode.providerNotReady);

        // back to pastry, whose features are held
        await api.setEvaluationContextAndWait(
          EvaluationContext(attributes: {'shop': 'pastry'}),
        );
        expect(api.getClient().getStringValue('who', ''), 'pastry');
        expect(transport!.headers, ['shop=pastry'], reason: 'nothing fetched');
        await sub.cancel();
      },
    );

    // conformance: single-context
    test(
      'during a context change, the old values are STALE, then not ready',
      () async {
        await api.setEvaluationContextAndWait(
          EvaluationContext(attributes: {'shop': 'pastry'}),
        );
        final p = provider(
          'env/key',
          waitForReady: const Duration(milliseconds: 100),
        );
        await api.setProviderAndWait(p);
        final client = api.getClient();

        final arrived = Completer<void>();
        transport!.hold = arrived.future;
        final changed = api.setEvaluationContextAndWait(
          EvaluationContext(attributes: {'shop': 'chicken'}),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // within waitForReady: the previous context's value, as STALE
        final stale = client.getStringDetails('who', 'kwong');
        expect(stale.value, 'pastry');
        expect(stale.reason, 'STALE');
        expect(stale.variant, 'by-user');
        expect(stale.errorCode, isNull);

        // after it: the default, not ready
        await changed;
        await Future<void>.delayed(const Duration(milliseconds: 120));
        final late = client.getStringDetails('who', 'kwong');
        expect(late.value, 'kwong');
        expect(late.errorCode, ErrorCode.providerNotReady);

        // the new context's features: resolved normally
        arrived.complete();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        final current = client.getStringDetails('who', 'kwong');
        expect(current.value, 'chicken');
        expect(current.reason, 'TARGETING_MATCH');
      },
    );

    // conformance: late-context-features-event
    group("a new context's features", () {
      late FeatureHubProvider p;
      late List<(ProviderEventType, List<String>)> events;

      setUp(() async {
        await api.setEvaluationContextAndWait(
          EvaluationContext(attributes: {'shop': 'pastry'}),
        );
        p = provider('env/key', waitForReady: const Duration(milliseconds: 50));
        await api.setProviderAndWait(p);
        events = [];
        final sub = p.events.listen(
          (e) => events.add((e.type, e.flagsChanged)),
        );
        addTearDown(sub.cancel);
      });

      Future<void> change(String shop) => api.setEvaluationContextAndWait(
        EvaluationContext(attributes: {'shop': shop}),
      );

      test('arriving after the change timed out are announced, once', () async {
        final arrived = Completer<void>();
        transport!.hold = arrived.future;
        await change('chicken');
        expect(events.map((e) => e.$1), [
          ProviderEventType.reconciling,
          ProviderEventType.contextChanged,
        ]);
        events.clear();

        arrived.complete();
        await pumpEventQueue();
        expect(events.single.$1, ProviderEventType.configurationChanged);
        expect(
          events.single.$2,
          unorderedEquals([for (final f in bundle()) f.key]),
        );
        expect(api.getClient().getStringValue('who', ''), 'chicken');

        // told once: the same features again are no change
        p.repository!.notify(SSEResultState.features, bundle('shop=chicken'));
        await pumpEventQueue();
        expect(events, hasLength(1));
      });

      test('also when a version has changed too', () async {
        final arrived = Completer<void>();
        transport!.hold = arrived.future;
        await change('chicken');
        events.clear();
        p.repository!.contextChanging();
        final features = bundle('shop=chicken')
          ..removeWhere((f) => f.key == 'empty')
          ..firstWhere((f) => f.key == 'limit').version = 2;
        p.repository!.notify(SSEResultState.features, features);
        await pumpEventQueue();
        expect(events.single.$1, ProviderEventType.configurationChanged);
        // 'empty' has gone, which is a change too
        expect(
          events.single.$2,
          unorderedEquals([for (final f in bundle()) f.key]),
        );
        arrived.complete();
      });

      test('arriving in time are not', () async {
        await change('chicken');
        await pumpEventQueue();
        expect(events.map((e) => e.$1), [
          ProviderEventType.reconciling,
          ProviderEventType.contextChanged,
        ]);
      });

      test('nor when a later change has its features in time', () async {
        final arrived = Completer<void>();
        transport!.hold = arrived.future;
        await change('chicken');
        transport!.hold = null;
        await change('fiona');
        await pumpEventQueue();
        expect(events.map((e) => e.$1), [
          ProviderEventType.reconciling,
          ProviderEventType.contextChanged,
          ProviderEventType.reconciling,
          ProviderEventType.contextChanged,
        ]);
        expect(api.getClient().getStringValue('who', ''), 'fiona');
        arrived.complete();
      });
    });

    test('an invalid context is an error', () async {
      final p = provider('env/key');
      await api.setProviderAndWait(p);
      final events = <ProviderEvent>[];
      final sub = p.events.listen(events.add);

      await expectLater(
        api.setEvaluationContextAndWait(
          EvaluationContext(
            attributes: {
              'nested': {'a': 1},
            },
          ),
        ),
        throwsA(isA<OpenFeatureException>()),
      );
      expect(events.last.errorCode, ErrorCode.invalidContext);
      await sub.cancel();
    });
  });

  test('a rejected key fails initialization, closing the stores', () async {
    final store = _RecordingStore([]);
    final p = provider('env/key*secret', fail: true, stores: [store]);
    await expectLater(
      api.setProviderAndWait(p),
      throwsA(
        isA<OpenFeatureException>().having(
          (e) => e.errorCode,
          'errorCode',
          ErrorCode.providerFatal,
        ),
      ),
    );
    expect(store.events, ['attach env', 'close']);
  });

  // conformance: one-connection
  test('initialized many times at once, it has one connection, and none once '
      'shut down', () async {
    final made = <_OwnTransport>[];
    final arrived = Completer<void>();
    final p = FeatureHubProvider(
      transportFactory: (target) {
        final own = _OwnTransport(target.repository, null, arrived.future);
        made.add(own);
        return own;
      },
    );
    final all = Future.wait([
      for (var i = 0; i < 20; i++)
        p.initialize(EvaluationContext(attributes: {'shop': 'chicken'})),
    ]);
    await pumpEventQueue();
    arrived.complete();
    await all;
    expect(made.single.calls, ['start', 'started']);
    expect(
      p.resolveBooleanValue('flag', false, EvaluationContext()).value,
      true,
    );
    await p.shutdown();
    expect(made.single.calls, ['start', 'started', 'close']);
  });

  group('a context given while initializing is the one used', () {
    late List<String?> asked;
    late Completer<void> attached;
    late Completer<void> arrived;
    late FeatureHubProvider p;

    setUp(() {
      asked = [];
      attached = Completer();
      arrived = Completer();
      p = FeatureHubProvider(
        stores: [_SlowStore(attached.future)],
        transportFactory: (target) =>
            _ContextTransport(target, asked, arrived.future),
      );
    });
    tearDown(() => p.shutdown());

    final pastry = EvaluationContext(attributes: {'shop': 'pastry'});
    final chicken = EvaluationContext(attributes: {'shop': 'chicken'});
    String who() => p.resolveStringValue('who', 'nobody', chicken).value;

    for (final (name, change) in [
      ('changed', () => p.onContextChanged(pastry, chicken)),
      ('initialized again', () => p.initialize(chicken)),
    ]) {
      test('$name while its stores attach', () async {
        final first = p.initialize(pastry);
        await pumpEventQueue();
        final second = change();
        attached.complete();
        arrived.complete();
        await Future.wait([first, second]);
        expect(asked, ['shop=chicken']);
        expect(who(), 'shop=chicken');
      });

      test('$name while it starts', () async {
        attached.complete();
        final first = p.initialize(pastry);
        await pumpEventQueue();
        final second = change();
        arrived.complete();
        await Future.wait([first, second]);
        expect(asked, ['shop=pastry', 'shop=chicken']);
        expect(who(), 'shop=chicken');
      });
    }
  });

  group('with a transport of your own that is slow or broken', () {
    late _OwnTransport own;

    // conformance: bounded-waits
    test('one whose start never returns fails after waitForReady', () async {
      final p = FeatureHubProvider(
        waitForReady: const Duration(milliseconds: 100),
        transportFactory: (target) => own = _OwnTransport(
          target.repository,
          null,
          Completer<void>().future,
        ),
      );
      final events = <ProviderEvent>[];
      p.events.listen(events.add);
      await p
          .initialize(EvaluationContext(attributes: {'shop': 'chicken'}))
          .timeout(const Duration(seconds: 2));
      expect(events.single.type, ProviderEventType.error);
      expect(events.single.errorCode, ErrorCode.general);
      expect(own.calls, ['start'], reason: 'features may still arrive');
      await p.shutdown();
      expect(own.calls, ['start', 'close']);
    });

    FeatureHubProvider starting(Future<void> starting, fh.FeatureStore store) =>
        FeatureHubProvider(
          waitForReady: const Duration(milliseconds: 50),
          stores: [store],
          transportFactory: (target) =>
              own = _OwnTransport(target.repository, null, starting),
        );

    test('features arriving after the timeout make it ready', () async {
      final store = _RecordingStore([]);
      final arrived = Completer<void>();
      final p = starting(arrived.future, store);
      final events = <ProviderEventType>[];
      p.events.listen((e) => events.add(e.type));
      await expectLater(
        api.setProviderAndWait(p),
        throwsA(isA<OpenFeatureException>()),
      );
      expect(own.calls, ['start']);
      expect(store.events, [startsWith('attach')]);
      expect(api.getClient().getBooleanValue('flag', false), false);

      arrived.complete();
      await pumpEventQueue();
      expect(api.getClient().getBooleanValue('flag', false), true);
      expect(events, [ProviderEventType.error, ProviderEventType.ready]);
    });

    test('not ready in time, reading a flag asks for the features', () async {
      late _OnRefresh passive;
      final p = FeatureHubProvider(
        mode: FeatureHubUpdateMode.passivePolling,
        waitForReady: const Duration(milliseconds: 50),
        transportFactory: (target) => passive = _OnRefresh(target.repository),
      );
      await expectLater(
        api.setProviderAndWait(p),
        throwsA(isA<OpenFeatureException>()),
      );
      expect(api.getClient().getBooleanValue('flag', false), false);
      expect(passive.refreshes, 1);
      await pumpEventQueue();
      expect(api.getClient().getBooleanValue('flag', false), true);
    });

    test('a flag read while it is starting asks for nothing', () async {
      late _OnRefresh passive;
      final attaching = Completer<void>();
      final p = FeatureHubProvider(
        mode: FeatureHubUpdateMode.passivePolling,
        waitForReady: const Duration(milliseconds: 50),
        stores: [_RecordingStore([], attaching.future)],
        transportFactory: (target) => passive = _OnRefresh(target.repository),
      );
      final starting = p.initialize(
        EvaluationContext(attributes: {'shop': 'chicken'}),
      );
      p.resolveBooleanValue('flag', false, EvaluationContext());
      expect(passive.refreshes, 0);
      attaching.complete();
      await starting;
      await p.shutdown();
    });

    test('a rejection after the timeout is final', () async {
      final store = _RecordingStore([]);
      final p = starting(Completer<void>().future, store);
      final events = <ProviderEvent>[];
      p.events.listen(events.add);
      await p.initialize(EvaluationContext(attributes: {'shop': 'chicken'}));
      own.repository.notify(SSEResultState.failure, null);
      await pumpEventQueue();
      expect(events.map((e) => e.errorCode), [
        ErrorCode.general,
        ErrorCode.providerFatal,
      ]);
      expect(own.calls, ['start', 'close']);
      expect(store.events, [startsWith('attach'), 'close']);
      await p.shutdown();
    });

    test('initialized again after the timeout, only the new one is '
        'used', () async {
      final p = starting(Completer<void>().future, _RecordingStore([]));
      await p.initialize(EvaluationContext(attributes: {'shop': 'chicken'}));
      final first = own;
      await p.initialize(EvaluationContext(attributes: {'shop': 'chicken'}));
      expect(own, isNot(same(first)));
      expect(first.calls, ['start', 'close']);
      expect(own.calls, ['start']);
      await p.shutdown();
    });

    test('a refresh that fails leaves the features held', () async {
      for (final now in [true, false]) {
        await api.setProviderAndWait(
          FeatureHubProvider(
            mode: FeatureHubUpdateMode.passivePolling,
            transportFactory: (target) =>
                _FailingRefresh(target.repository, now: now),
          ),
        );
        expect(api.getClient().getBooleanValue('flag', false), true);
        // an unhandled error would fail the test
        await pumpEventQueue();
      }
    });

    test('one that cannot start fails initialization, and is closed; the '
        'provider can be initialized again', () async {
      final store = _RecordingStore([]);
      Object? error = StateError('no route to kwong');
      final p = FeatureHubProvider(
        stores: [store],
        transportFactory: (target) =>
            own = _OwnTransport(target.repository, error, null),
      );
      final events = <ProviderEvent>[];
      p.events.listen(events.add);

      await p.initialize(EvaluationContext(attributes: {'shop': 'chicken'}));
      expect(events.single.type, ProviderEventType.error);
      expect(events.single.errorCode, ErrorCode.general);
      expect(events.single.message, contains('no route to kwong'));
      expect(own.calls, ['start', 'close']);
      expect(store.events, [startsWith('attach'), 'close']);
      expect(p.repository, isNull);

      error = null;
      await p.initialize(EvaluationContext(attributes: {'shop': 'chicken'}));
      expect(events.last.type, ProviderEventType.ready);
      expect(own.calls, ['start']);
      await p.shutdown();
    });

    for (final stored in [<FeatureState>[], bundle()]) {
      final having = stored.isEmpty
          ? 'an empty store'
          : 'a store with features';

      test('shut down while attaching $having, it never starts', () async {
        final attaching = Completer<void>();
        final store = _RecordingStore(stored, attaching.future);
        final next = _RecordingStore([]);
        final p = FeatureHubProvider(
          stores: [store, next],
          waitForReady: const Duration(milliseconds: 100),
          transportFactory: (target) =>
              own = _OwnTransport(target.repository, null, null),
        );
        final events = <ProviderEventType>[];
        p.events.listen((e) => events.add(e.type));

        final initialized = p.initialize(
          EvaluationContext(attributes: {'shop': 'chicken'}),
        );
        await pumpEventQueue();
        await p.shutdown();
        attaching.complete();
        await initialized;
        expect(own.calls, isNot(contains('start')));
        expect(store.connected, false);
        expect(next.events, isNot(contains(startsWith('attach'))));
        expect(events, [ProviderEventType.error]);
      });

      test('shut down while starting with $having, it is closed', () async {
        final starting = Completer<void>();
        final store = _RecordingStore(stored);
        final p = FeatureHubProvider(
          stores: [store],
          waitForReady: const Duration(milliseconds: 100),
          transportFactory: (target) =>
              own = _OwnTransport(target.repository, null, starting.future),
        );
        final events = <ProviderEventType>[];
        p.events.listen((e) => events.add(e.type));

        final initialized = p.initialize(
          EvaluationContext(attributes: {'shop': 'chicken'}),
        );
        await pumpEventQueue();
        await p.shutdown();
        starting.complete();
        await initialized;
        expect(own.calls, contains('started'));
        expect(own.calls.last, 'close', reason: 'after it started');
        expect(store.connected, false);
        expect(events, [ProviderEventType.error]);
      });
    }
  });

  test('an invalid initial context starts nothing', () async {
    final store = _RecordingStore([]);
    final p = provider('env/key', stores: [store]);
    await p.initialize(
      EvaluationContext(
        attributes: {
          'nested': {'a': 1},
        },
      ),
    );
    expect(store.events, isEmpty);
    expect(p.repository, isNull);
  });

  test('resolutions before initialization are not ready', () {
    final p = provider('env/key*secret');
    final result = p.resolveBooleanValue(
      'flag',
      false,
      EvaluationContext.empty,
    );
    expect(result.value, false);
    expect(result.errorCode, ErrorCode.providerNotReady);
  });
}

/// A store that holds [stored] and records what it sees.
/// A transport that throws [error], if any, when started; else it waits for
/// [starting], if given, and has features.
class _OwnTransport implements fh.FeatureHubTransport {
  final fh.ClientFeatureRepository repository;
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
    repository.notify(SSEResultState.features, bundle());
  }

  @override
  Future<void> contextChanged() async {}

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async => calls.add('close');
}

/// Gives no features when started, only when a flag being read asks.
class _OnRefresh extends _OwnTransport {
  int refreshes = 0;

  _OnRefresh(fh.ClientFeatureRepository repository)
    : super(repository, null, null);

  @override
  Future<void> start() async {}

  @override
  Future<void> refreshIfStale() async {
    refreshes++;
    repository.notify(SSEResultState.features, bundle());
  }
}

class _FailingRefresh extends _OwnTransport {
  /// Throw at once, rather than from the future.
  final bool now;

  _FailingRefresh(fh.ClientFeatureRepository repository, {required this.now})
    : super(repository, null, null);

  @override
  Future<void> refreshIfStale() => now
      ? throw StateError('offline in isaan')
      : Future.error(StateError('offline in isaan'));
}

class _RecordingStore implements fh.FeatureStore {
  final List<FeatureState> stored;
  final events = <String>[];
  final updates = <fh.RawFeatureUpdate>[];
  StreamSubscription<fh.RawFeatureUpdate>? _sub;

  /// Attaching waits for this first, if given.
  final Future<void>? attaching;

  _RecordingStore(this.stored, [this.attaching]);

  @override
  bool get connected => _sub != null;

  @override
  Future<void> attach(fh.FeatureStoreTarget target) async {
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
class _FlagOff extends fh.ValueInterceptor {
  var closed = false;

  @override
  fh.ValueMatch matched(String key, FeatureState? featureState) =>
      key == 'flag' ? const fh.ValueMatch(true, false) : fh.ValueMatch.none;

  @override
  void close() => closed = true;
}

/// A transport of your own: gives a `who` feature whose value is the
/// context's shop, again whenever the context changes.
class _WhoTransport implements fh.FeatureHubTransport {
  final fh.FeatureHubTransportTarget target;

  /// Report the environment stale after the first features.
  final bool stale;

  /// Leave readiness Stale after the first features, as a context change in
  /// progress does, without the source stopping.
  final bool changing;

  _WhoTransport(this.target, {this.stale = false, this.changing = false});

  Future<void> _deliver() async {
    await Future<void>.delayed(Duration.zero);
    target.repository.notify(SSEResultState.features, [
      FeatureState(
        id: 'who',
        key: 'who',
        version: 1,
        type: FeatureValueType.STRING,
        value: target.contextAttributes['shop']?.single,
      ),
    ]);
    if (stale) target.repository.markEnvironmentStale();
    if (changing) target.repository.contextChanging();
  }

  @override
  Future<void> start() => _deliver();

  @override
  Future<void> contextChanged() => _deliver();

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}

/// Gives the feature "who" the context it was asked for.
class _ContextTransport implements fh.FeatureHubTransport {
  final fh.FeatureHubTransportTarget target;
  final List<String?> asked;
  final Future<void> arrived;

  _ContextTransport(this.target, this.asked, this.arrived);

  Future<void> _ask() async {
    final header = target.contextHeader;
    asked.add(header);
    await arrived;
    if (header != target.contextHeader) return;
    target.repository.notify(SSEResultState.features, [
      FeatureState(
        id: 'who',
        key: 'who',
        version: 1,
        l: false,
        type: FeatureValueType.STRING,
        value: header,
      ),
    ]);
  }

  @override
  Future<void> start() => _ask();

  @override
  Future<void> contextChanged() => _ask();

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}

class _SlowStore implements fh.FeatureStore {
  final Future<void> attached;

  _SlowStore(this.attached);

  @override
  Future<void> attach(fh.FeatureStoreTarget target) => attached;

  @override
  bool get connected => true;

  @override
  Future<void> close() async {}
}
