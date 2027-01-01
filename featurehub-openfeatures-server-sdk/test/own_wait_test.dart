// Each context has a request and a full waitForReady of its own, which its
// resolutions share, and one that is overtaken never has the newer context's
// value (featurehub-protocol.yaml
// providers.context_change.single_context.asynchronous_resolution own_wait and
// overtaken; conformance single-context, context-changed-by-a-listener).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
// ignore: implementation_imports
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart';
import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart';
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:openfeature_dart_server_sdk/feature_provider.dart';
import 'package:test/test.dart';

const _wait = Duration(seconds: 2);
const _free = EvaluationContext(
  attributes: {'targetingKey': 'ling', 'plan': 'free'},
);

/// How a provider gets its features.
enum _Way { streaming, active, passive, snapshot }

void main() {
  setUpAll(() => minPollingInterval = const Duration(milliseconds: 1));
  tearDownAll(() => minPollingInterval = defaultMinPollingInterval);

  late HttpServer server;
  late List<String> requests;

  /// The plans that are never answered (or only the start of their answer is
  /// sent), and how long others take.
  late Set<String> never;
  late Set<String> cutShort;
  late Map<String, Duration> delays;

  setUp(() async {
    requests = [];
    never = {};
    cutShort = {};
    delays = {};
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final snapshot = request.uri.path == '/snapshot';
      final plan = snapshot
          ? request.uri.queryParameters['plan'] ?? 'none'
          : RegExp(
                  'plan=([a-z]+)',
                ).firstMatch(request.headers.value('x-featurehub') ?? '')?[1] ??
                'none';
      requests.add(plan);
      if (never.contains(plan)) return;
      if (delays[plan] case final delay?) await Future<void>.delayed(delay);
      final features = [
        {
          'id': '1',
          'key': 'tofu',
          'version': 1,
          'type': 'STRING',
          'value': plan,
        },
      ];
      final response = request.response;
      final streaming = request.uri.path.startsWith('/features/');
      final body = snapshot
          ? jsonEncode({'sha': plan, 'features': features})
          : streaming
          ? 'event: features\ndata: ${jsonEncode(features)}\n\n'
          : jsonEncode([
              {'id': 'env', 'features': features},
            ]);
      if (streaming) {
        response.headers.contentType = ContentType('text', 'event-stream');
      }
      if (!streaming) {
        if (request.headers.value('if-none-match') == '"$plan"') {
          response.statusCode = HttpStatus.notModified;
          await response.close();
          return;
        }
        response.headers.set('etag', '"$plan"');
      }
      response.bufferOutput = false;
      if (cutShort.contains(plan)) {
        response.write(body.substring(0, 20));
        await response.flush().catchError((Object _) {});
        return;
      }
      response.write(body);
      if (streaming) {
        await response.flush().catchError((Object _) {});
      } else {
        await response.close().catchError((Object _) {});
      }
    });
  });

  FeatureHubProvider create(
    _Way way, {
    Duration interval = const Duration(minutes: 1),
    Duration? requestTimeout,
    List<ValueInterceptor> interceptors = const [],
  }) {
    final url = 'http://127.0.0.1:${server.port}';
    final snapshot = way == _Way.snapshot;
    final provider = FeatureHubProvider(
      host: snapshot ? null : url,
      apiKey: snapshot ? null : 'default/env/key',
      featuresUrl: snapshot ? '$url/snapshot' : null,
      sendContext: snapshot,
      mode: switch (way) {
        _Way.streaming => FeatureHubUpdateMode.streaming,
        _Way.passive => FeatureHubUpdateMode.passivePolling,
        _ => FeatureHubUpdateMode.activePolling,
      },
      pollInterval: way == _Way.streaming ? null : interval,
      waitForReady: _wait,
      requestTimeout: requestTimeout,
      interceptors: interceptors,
      environment: const {},
    );
    addTearDown(provider.shutdownProvider);
    return provider;
  }

  Future<FeatureHubProvider> start(
    _Way way, {
    Duration interval = const Duration(minutes: 1),
  }) async {
    final provider = create(way, interval: interval);
    await provider.initializeProvider(_free);
    return provider;
  }

  Future<Object?> read(FeatureHubProvider provider, String plan) async {
    final result = await provider.getStringFlag(
      'tofu',
      'the default',
      context: {'targetingKey': 'ling', 'plan': plan},
    );
    return result.errorCode ?? result.value;
  }

  for (final way in _Way.values) {
    for (final partly in [false, true]) {
      test('${way.name}: a plan that is ${partly ? 'only partly' : 'never'} '
          'answered does not use up the time of the next', () async {
        final provider = await start(way);
        (partly ? cutShort : never).add('paid');
        delays['gold'] = _wait * 0.75;
        final watch = Stopwatch()..start();
        Duration? paidTook;
        final paid = read(provider, 'paid').whenComplete(() {
          paidTook = watch.elapsed;
        });
        final results = await Future.wait([
          paid,
          read(provider, 'gold'),
          read(provider, 'gold'),
        ]);
        expect(results, [ErrorCode.PROVIDER_NOT_READY, 'gold', 'gold']);
        expect(paidTook, lessThan(_wait * 1.4));
        expect(requests, ['free', 'paid', 'gold']);
      });
    }

    test('${way.name}: resolutions for the same plan share one wait', () async {
      final provider = await start(way);
      never.addAll(['paid', 'gold']);
      final watch = Stopwatch()..start();
      final first = Future.wait([
        read(provider, 'paid'),
        read(provider, 'paid'),
        read(provider, 'gold'),
        read(provider, 'gold'),
      ]);
      await Future<void>.delayed(_wait ~/ 2);
      // (one made while it is waited for, or queued)
      final later = Future.wait([
        read(provider, 'paid').then((r) => (r, watch.elapsed)),
        read(provider, 'gold').then((r) => (r, watch.elapsed)),
      ]);
      expect(await first, everyElement(ErrorCode.PROVIDER_NOT_READY));
      final [(paid, paidAt), (gold, goldAt)] = await later;
      expect([paid, gold], everyElement(ErrorCode.PROVIDER_NOT_READY));
      expect(paidAt, lessThan(_wait * 1.4));
      expect(goldAt, lessThan(_wait * 2.4));
      expect(requests, ['free', 'paid', 'gold']);

      // and the next waits again, for its whole time, without asking again
      watch.reset();
      expect(await read(provider, 'gold'), ErrorCode.PROVIDER_NOT_READY);
      expect(watch.elapsed, greaterThan(_wait * 0.9));
      expect(watch.elapsed, lessThan(_wait * 1.4));
      expect(requests, ['free', 'paid', 'gold']);
    });

    test('${way.name}: a listener told of a plan\'s features reads a flag for '
        'another plan', () async {
      final provider = await start(way);
      final gold = Completer<Object?>();
      final repository = provider.repository!;
      repository.featuresChangedStream.listen((_) {
        if (repository.evaluate('tofu').value != 'paid') return;
        if (!gold.isCompleted) gold.complete(read(provider, 'gold'));
      });
      expect(
        await read(provider, 'paid'),
        anyOf('paid', ErrorCode.PROVIDER_NOT_READY),
      );
      expect(await gold.future, 'gold');
    });
  }

  /// What the application does itself, on the connection.
  Future<Readyness> change(FeatureHubProvider provider, String plan) =>
      FeatureHubConnection.openFor(provider.repository!)!.setContext(
        mapEvaluationContext({'targetingKey': 'ling', 'plan': plan}),
        _wait,
      );

  for (final way in _Way.values) {
    test('${way.name}: resolutions overtaken by a plan the application sets '
        'end at once, and never change it back', () async {
      final provider = await start(way);
      never.add('paid');
      delays['gold'] = const Duration(milliseconds: 600);
      final watch = Stopwatch()..start();
      final overtaken = [
        read(provider, 'paid'),
        // (queued: it has not been asked for)
        read(provider, 'basic'),
      ];
      final queued = read(provider, 'gold');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final changed = change(provider, 'gold');
      expect(
        await Future.wait(overtaken),
        everyElement(ErrorCode.PROVIDER_NOT_READY),
      );
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
      expect(await changed, Readyness.Ready);
      expect(await queued, 'gold');
      expect(await read(provider, 'gold'), 'gold');
      expect(requests, ['free', 'paid', 'gold']);
    });

    test('${way.name}: a listener changes the plan straight back', () async {
      final provider = await start(way);
      var changes = 0;
      late Future<Readyness> back;
      await provider.repository!.clientContext.registerChangeHandler((
        header,
      ) async {
        if (header!.contains('paid') && changes++ == 0) {
          back = change(provider, 'free');
        }
      });
      await change(provider, 'paid');
      expect(await back, Readyness.Ready);
      expect(await read(provider, 'free'), 'free');
      expect(requests.last, 'free');
      expect(requests.length, greaterThan(1));
      changes = 1;
      requests.clear();

      // and one told that readiness is Stale
      final told = Completer<Future<Readyness>>();
      final stale = provider.repository!.readynessStream
          .where((r) => r == Readyness.Stale)
          .listen((_) {
            if (!told.isCompleted) told.complete(change(provider, 'free'));
          });
      await change(provider, 'paid');
      expect(await (await told.future), Readyness.Ready);
      await stale.cancel();
      expect(await read(provider, 'free'), 'free');
      expect(requests.last, 'free');
      expect(provider.repository!.readyness, Readyness.Ready);
    });

    test('${way.name}: the first plan is never answered', () async {
      never.add('free');
      final provider = create(way);
      final started = provider.initializeProvider(_free);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(await read(provider, 'paid'), 'paid');
      await started;
      expect(requests, ['free', 'paid']);
    });
  }

  for (final when in ['while it is waited for', 'as its features come']) {
    test('the application sets the same plan again $when, with another queued: '
        'it is the last one asked for', () async {
      final provider = await start(_Way.passive);
      delays['paid'] = const Duration(milliseconds: 300);
      Future<Readyness>? again;
      if (when == 'as its features come') {
        final repository = provider.repository!;
        // (told as soon as they are there, before the resolutions are made)
        repository.rawFeatureUpdates.listen((_) {
          again ??= change(provider, 'paid');
        });
      }
      final paid = read(provider, 'paid');
      final gold = read(provider, 'gold');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (when == 'while it is waited for') again = change(provider, 'paid');
      expect(await paid, 'paid');
      expect(await gold, ErrorCode.PROVIDER_NOT_READY);
      expect(await again, Readyness.Ready);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(requests, ['free', 'paid']);
      expect(provider.repository!.evaluate('tofu').value, 'paid');
    });
  }

  test('a resolution that waits for a refresh is overtaken too', () async {
    final provider = await start(
      _Way.passive,
      interval: const Duration(milliseconds: 50),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    never.add('free');
    final free = read(provider, 'free');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(requests, ['free', 'free']);
    expect(await change(provider, 'gold'), Readyness.Ready);
    expect(await free, ErrorCode.PROVIDER_NOT_READY);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(requests, ['free', 'free', 'gold']);
  });

  for (final way in [_Way.active, _Way.snapshot]) {
    test('${way.name}: a request answered only in part ends with its timeout, '
        'and polling goes on', () async {
      cutShort.add('free');
      final provider = create(
        way,
        interval: const Duration(milliseconds: 50),
        requestTimeout: const Duration(milliseconds: 200),
      );
      final started = provider.initializeProvider(_free);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      cutShort.clear();
      await started;
      expect(await read(provider, 'free'), 'free');
    });
  }

  test('an interceptor that reads a flag gets its value', () async {
    late FeatureHubProvider provider;
    final read2 = Completer<Object?>();
    provider = create(
      _Way.passive,
      interceptors: [
        _Interceptor(() {
          if (!read2.isCompleted) read2.complete(read(provider, 'paid'));
        }),
      ],
    );
    await provider.initializeProvider(_free);
    expect(await read(provider, 'paid'), 'paid');
    expect(await read2.future, 'paid');
  });
}

class _Interceptor extends ValueInterceptor {
  final void Function() told;
  _Interceptor(this.told);

  @override
  ValueMatch matched(String key, Object? featureState) {
    told();
    return ValueMatch.none;
  }
}
