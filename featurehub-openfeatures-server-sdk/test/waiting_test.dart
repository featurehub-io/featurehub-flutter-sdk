// Whatever waits for a context's features asks for them again, at most once an
// interval (featurehub-protocol.yaml polling_transport.passive_polling
// awaiting_features and awaiting_with_zero_interval; conformance
// waiting-asks-again, waiting-zero-interval, stale-unreadable-body).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
// ignore: implementation_imports
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart';
import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart';
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:openfeature_dart_server_sdk/feature_provider.dart';
import 'package:openfeature_dart_server_sdk/provider_lifecycle.dart';
import 'package:test/test.dart';

const _long = Duration(seconds: 30);
const _soon = Duration(seconds: 3);

void main() {
  setUpAll(() => minPollingInterval = const Duration(milliseconds: 1));
  tearDownAll(() => minPollingInterval = defaultMinPollingInterval);

  late HttpServer server;

  /// Each request's plan, and when it came.
  late List<({String plan, DateTime at})> requests;

  /// How many of the next requests for each plan fail.
  late Map<String, int> failures;

  /// The interval FeatureHub asks for, in seconds.
  int? serverInterval;

  /// Whether every request is answered 403.
  var rejecting = false;
  late FeatureHubProvider provider;

  setUp(() async {
    requests = [];
    failures = {};
    serverInterval = null;
    rejecting = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final header = request.headers.value('x-featurehub') ?? '';
      final plan = RegExp('plan=([a-z]+)').firstMatch(header)?[1] ?? 'none';
      requests.add((plan: plan, at: DateTime.now()));
      final left = failures[plan] ?? 0;
      if (rejecting) {
        request.response.statusCode = 403;
      } else if (left > 0) {
        failures[plan] = left - 1;
        request.response.statusCode = 503;
      } else {
        request.response.write(
          jsonEncode([
            {
              'id': 'env',
              'pollInterval': ?serverInterval,
              'features': [
                {
                  'id': '1',
                  'key': 'tofu',
                  'version': 1,
                  'type': 'STRING',
                  'value': 'for $plan',
                },
              ],
            },
          ]),
        );
      }
      await request.response.close();
    });
  });
  tearDown(() async {
    await provider.shutdownProvider();
    await server.close(force: true);
  });

  FeatureHubProvider make(
    Duration interval, {
    Duration wait = _long,
    String apiKey = 'default/env/key',
    FeatureHubUpdateMode mode = FeatureHubUpdateMode.passivePolling,
  }) => provider = FeatureHubProvider(
    host: 'http://127.0.0.1:${server.port}',
    apiKey: apiKey,
    mode: mode,
    pollInterval: interval,
    waitForReady: wait,
    environment: const {},
  );

  Map<String, Object?> plan(String plan) => {
    'targetingKey': 'ling',
    'plan': plan,
  };
  EvaluationContext initial() => EvaluationContext(attributes: plan('free'));
  Future<FlagEvaluationResult<String>> tofu(String p) =>
      provider.getStringFlag('tofu', 'the default', context: plan(p));

  test('a resolution asks again after an interval, not before', () async {
    await make(const Duration(milliseconds: 400)).initializeProvider(initial());
    failures['paid'] = 1;
    final result = await tofu('paid').timeout(_soon);
    expect(result.value, 'for paid');
    final paid = [
      for (final r in requests)
        if (r.plan == 'paid') r.at,
    ];
    expect(paid, hasLength(2));
    expect(
      paid[1].difference(paid[0]),
      greaterThanOrEqualTo(const Duration(milliseconds: 390)),
    );
  });

  test("or after FeatureHub's own interval, if it gave one", () async {
    minServerPollInterval = const Duration(seconds: 1);
    addTearDown(() => minServerPollInterval = const Duration(seconds: 5));
    serverInterval = 1;
    await make(const Duration(milliseconds: 50)).initializeProvider(initial());
    failures['paid'] = 1;
    expect((await tofu('paid').timeout(_soon)).value, 'for paid');
    final paid = [
      for (final r in requests)
        if (r.plan == 'paid') r.at,
    ];
    expect(paid, hasLength(2));
    expect(
      paid[1].difference(paid[0]),
      greaterThanOrEqualTo(const Duration(milliseconds: 990)),
    );
  });

  test('and again, until it has them', () async {
    await make(const Duration(milliseconds: 100)).initializeProvider(initial());
    failures['paid'] = 3;
    expect((await tofu('paid').timeout(_soon)).value, 'for paid');
    expect(requests.where((r) => r.plan == 'paid'), hasLength(4));
  });

  test('nothing asks once the wait is over', () async {
    await make(
      const Duration(milliseconds: 200),
      wait: const Duration(milliseconds: 100),
    ).initializeProvider(initial());
    failures['paid'] = 100;
    final result = await tofu('paid').timeout(_soon);
    expect(result.errorCode, ErrorCode.PROVIDER_NOT_READY);
    final asked = requests.length;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(requests, hasLength(asked));
  });

  test('initialisation asks again', () async {
    failures['free'] = 1;
    await make(
      const Duration(milliseconds: 100),
    ).initializeProvider(initial()).timeout(_soon);
    expect((await tofu('free')).value, 'for free');
  });

  test('shutting down ends the wait at once', () async {
    await make(const Duration(minutes: 1)).initializeProvider(initial());
    failures['paid'] = 100;
    final waiting = [tofu('paid'), tofu('paid')];
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await provider.shutdownProvider();
    for (final result in await Future.wait(waiting).timeout(_soon)) {
      expect(result.errorCode, ErrorCode.PROVIDER_NOT_READY);
    }
  });

  for (final when in ['while it initialises', 'once that has timed out']) {
    test('a new plan, before any features and $when, is asked for and waited '
        'for', () async {
      failures['free'] = 100;
      final started = make(
        const Duration(minutes: 1),
        wait: const Duration(milliseconds: 500),
      ).initializeProvider(initial()).catchError((_) {});
      if (when == 'once that has timed out') {
        await started;
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      expect(requests.map((r) => r.plan), ['free']);
      // the same one makes no request of its own
      expect((await tofu('free')).errorCode, ErrorCode.PROVIDER_NOT_READY);
      expect(requests, hasLength(1));
      final [first, second] = await Future.wait([tofu('paid'), tofu('paid')]);
      expect((first.value, second.value), ('for paid', 'for paid'));
      expect(requests.map((r) => r.plan), ['free', 'paid']);
      await started;
      expect((await tofu('paid')).value, 'for paid');
      expect(requests, hasLength(2));
    });
  }

  test('a new plan that fails too, before any features, waits again', () async {
    failures.addAll({'free': 100, 'paid': 2});
    await make(
      const Duration(milliseconds: 300),
      wait: const Duration(milliseconds: 200),
    ).initializeProvider(initial()).catchError((_) {});
    final watch = Stopwatch()..start();
    final early = await tofu('paid');
    expect(early.errorCode, ErrorCode.PROVIDER_NOT_READY);
    expect(early.value, 'the default');
    expect(watch.elapsedMilliseconds, inInclusiveRange(150, 1000));
    var last = early;
    for (var i = 0; i < 8 && last.errorCode != null; i++) {
      last = await tofu('paid');
    }
    expect(last.value, 'for paid');
    expect(requests.where((r) => r.plan == 'paid'), hasLength(3));
  });

  test('a new plan that is rejected before any features is fatal', () async {
    failures['free'] = 100;
    await make(
      const Duration(minutes: 1),
      wait: const Duration(milliseconds: 300),
    ).initializeProvider(initial()).catchError((_) {});
    rejecting = true;
    final result = await tofu('paid').timeout(_soon);
    expect(result.errorCode, ErrorCode.PROVIDER_FATAL);
    expect(result.value, 'the default');
  });

  test('shutting down ends an initialisation at once', () async {
    failures['free'] = 100;
    final waiting = expectLater(
      make(const Duration(minutes: 1)).initializeProvider(initial()),
      throwsA(isA<ProviderException>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await provider.shutdownProvider();
    await waiting.timeout(_soon);
  });

  for (final mode in [
    FeatureHubUpdateMode.passivePolling,
    FeatureHubUpdateMode.activePolling,
  ]) {
    test('with an interval of 0 (${mode.name}) a resolution ends once the '
        'request has failed', () async {
      await make(Duration.zero, mode: mode).initializeProvider(initial());
      failures['paid'] = 100;
      for (var i = 0; i < 2; i++) {
        final result = await tofu('paid').timeout(_soon);
        expect(result.errorCode, ErrorCode.PROVIDER_NOT_READY);
        expect(result.value, 'the default');
      }
      expect(requests.where((r) => r.plan == 'paid'), hasLength(1));
      expect((await tofu('free').timeout(_soon)).value, 'for free');
    });
  }

  // providers.initialisation.only_request_failed; conformance
  // initialisation-zero-interval
  for (final mode in [
    FeatureHubUpdateMode.passivePolling,
    FeatureHubUpdateMode.activePolling,
  ]) {
    for (final (kind, apiKey) in [
      ('server', 'default/env/key'),
      ('client', 'default/env/key*x'),
    ]) {
      test('with an interval of 0 (${mode.name}, $kind-evaluated) '
          'initialisation fails once its request has', () async {
        failures['free'] = failures['none'] = 100;
        final p = make(Duration.zero, mode: mode, apiKey: apiKey);
        await expectLater(
          p.initializeProvider(initial()).timeout(_soon),
          throwsA(
            isA<ProviderException>()
                .having((e) => e.code, 'code', isNot(ErrorCode.PROVIDER_FATAL))
                .having((e) => e.message, 'message', isNot(contains('within'))),
          ),
        );
        expect(requests, hasLength(1));
        // a store can still bring features
        final ready = p.providerEvents.firstWhere(
          (e) => e.type == ProviderLifecycleEventType.PROVIDER_READY,
        );
        p.repository!.notify(SSEResultState.features, [
          FeatureState(
            id: '1',
            key: 'tofu',
            version: 1,
            type: FeatureValueType.STRING,
            value: 'stored',
          ),
        ]);
        await ready.timeout(_soon);
      });
    }
  }

  test('a 236 that cannot be read is an error, and polling goes on', () async {
    await server.close(force: true);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final bodies = [
      '<html>not JSON</html>',
      '[{"id":"env","features":[{"id":"1","key":"tofu","version":1,'
          '"type":"STRING","value":"the last"}]}]',
    ];
    var asked = 0;
    server.listen((request) async {
      asked++;
      request.response
        ..statusCode = 236
        ..write(bodies.removeAt(0));
      await request.response.close();
    });
    final p = make(
      const Duration(milliseconds: 200),
      mode: FeatureHubUpdateMode.activePolling,
    );
    final initialised = p.initializeProvider(initial());
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(asked, 1);
    expect(p.repository!.environmentStale, false);
    await initialised.timeout(_soon);
    expect((await tofu('free')).value, 'the last');
    expect(p.repository!.environmentStale, true);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(asked, 2);
  });

  test('no event or error has the query of a features URL', () async {
    final messages = <String>[];
    await server.close(force: true);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.statusCode = 403;
      await request.response.close();
    });
    final url =
        'http://chago:kwong-pastry@127.0.0.1:${server.port}/juad?token=char-siu';
    for (final failing in [false, true]) {
      final p = provider = FeatureHubProvider(
        featuresUrl: url,
        pollInterval: const Duration(minutes: 1),
        environment: const {},
        transportFactory: failing ? (_) => _Broken(url) : null,
      );
      p.providerEvents.listen((e) => messages.add(e.message));
      try {
        await p.initializeProvider(initial());
      } catch (e) {
        messages.add('$e');
      }
      await pumpEventQueue();
    }
    expect(messages, isNotEmpty);
    for (final secret in ['chago', 'kwong-pastry', 'char-siu']) {
      expect(messages.join('\n'), isNot(contains(secret)));
    }
  });
}

class _Broken implements FeatureHubTransport {
  final String url;

  _Broken(this.url);

  @override
  Future<void> start() async => throw StateError('no route to $url');

  @override
  Future<void> contextChanged() async {}

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}
