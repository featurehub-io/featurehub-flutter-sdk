// A poll for a context that has changed since is cancelled, and the new
// context's does not wait for it, whether or not the HTTP client can cancel it
// (featurehub-protocol.yaml providers.context_change.requests
// changed_by_a_listener.in_flight, and
// single_context.asynchronous_resolution.own_wait).
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

const _wait = Duration(seconds: 5);

/// Answers each plan with its name as a feature's value, except that the paid
/// plan is not answered until [late] completes.
class _Adapter implements HttpClientAdapter {
  final bool cancels;
  final requests = <String>[];
  final cancelled = <String>[];
  final extras = <Map<String, dynamic>>[];
  final late = Completer<void>();

  _Adapter({required this.cancels});

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final context = '${options.headers['x-featurehub']} ${options.uri.query}';
    final plan = RegExp('plan=([a-z]+)').firstMatch(context)![1]!;
    requests.add(plan);
    extras.add(options.extra);
    if (cancels) {
      cancelFuture?.whenComplete(() => cancelled.add(plan)).ignore();
    }
    if (plan == 'paid') await late.future;
    final features = [
      {'id': '1', 'key': 'tofu', 'version': 1, 'type': 'STRING', 'value': plan},
    ];
    return ResponseBody.fromString(
      jsonEncode(
        options.uri.path == '/snapshot'
            ? {'features': features}
            : [
                {'id': 'env', 'features': features},
              ],
      ),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  MappedContext plan(String plan) =>
      mapEvaluationContext({'targetingKey': 'ling', 'plan': plan});

  for (final snapshot in [false, true]) {
    for (final cancels in [true, false]) {
      test('${snapshot ? 'your own server' : 'FeatureHub'}: the plan changes '
          'again before the last is answered, and the HTTP client '
          '${cancels ? 'cancels' : 'cannot cancel'} that request', () async {
        final adapter = _Adapter(cancels: cancels);
        final connection = FeatureHubConnection(
          host: snapshot ? null : 'http://kwong.test',
          apiKey: snapshot ? null : 'default/env/key',
          featuresUrl: snapshot ? 'http://kwong.test/snapshot' : null,
          sendContext: snapshot,
          mode: FeatureHubUpdateMode.passivePolling,
          pollInterval: const Duration(minutes: 1),
          dio: Dio()..httpClientAdapter = adapter,
        );
        addTearDown(connection.close);
        final repository = connection.repository;
        await connection.startAndWait(_wait, context: plan('free'));
        final paid = connection.setContext(plan('paid'), _wait);
        await pumpEventQueue();
        expect(adapter.requests, ['free', 'paid']);

        expect(
          await connection.setContext(plan('gold'), _wait),
          Readyness.Ready,
        );
        expect(repository.evaluate('tofu').value, 'gold');
        expect(await paid, Readyness.Ready);
        expect(adapter.requests, ['free', 'paid', 'gold']);
        expect(adapter.cancelled, cancels ? ['paid'] : isEmpty);

        // and if it is answered after all, that is ignored
        adapter.late.complete();
        await pumpEventQueue();
        expect(repository.evaluate('tofu').value, 'gold');
        expect(repository.readyness, Readyness.Ready);
        // (what the SDK cancels it with is not for an interceptor to see)
        expect(adapter.extras, everyElement(isEmpty));
      });
    }
  }

  for (final snapshot in [false, true]) {
    test('${snapshot ? 'your own server' : 'FeatureHub'}: a listener told of a '
        'new plan before the SDK changes it straight back, while a request is '
        'never answered', () async {
      final adapter = _Adapter(cancels: true);
      final repository = ClientFeatureRepository();
      late FeatureHubConnection connection;
      Future<Readyness>? back;
      // (registered first, so the SDK's own handlers never hear of free)
      repository.clientContext.registerChangeHandler((header) async {
        if (back == null && '$header'.contains('plan=free')) {
          back = connection.setContext(plan('paid'), _wait);
        }
      }).ignore();
      connection = FeatureHubConnection(
        host: snapshot ? null : 'http://kwong.test',
        apiKey: snapshot ? null : 'default/env/key',
        featuresUrl: snapshot ? 'http://kwong.test/snapshot' : null,
        sendContext: snapshot,
        repository: repository,
        mode: FeatureHubUpdateMode.passivePolling,
        pollInterval: const Duration(minutes: 1),
        dio: Dio()..httpClientAdapter = adapter,
      );
      addTearDown(connection.close);
      connection.startAndWait(_wait, context: plan('paid')).ignore();
      await pumpEventQueue();
      expect(adapter.requests, ['paid']);
      connection.setContext(plan('free'), _wait).ignore();
      await pumpEventQueue();
      // (the one for the plan before the change is not this one's)
      expect(adapter.cancelled, ['paid']);
      expect(adapter.requests, ['paid', 'paid']);
      adapter.late.complete();
      expect(await back, Readyness.Ready);
      expect(repository.evaluate('tofu').value, 'paid');
    });
  }

  test('shutting a repository down closes every interceptor once, though one '
      'fails or shuts it down again', () {
    final closed = <String>[];
    final repository = ClientFeatureRepository();
    repository
      ..addValueInterceptor(
        _Interceptor(() {
          closed.add('tofu');
          repository.shutdown();
          throw StateError('no more char-siu');
        }),
      )
      ..addValueInterceptor(_Interceptor(() => closed.add('juad')));
    repository.shutdown();
    expect(closed, ['tofu', 'juad']);
  });
}

class _Interceptor extends ValueInterceptor {
  final void Function() onClose;
  _Interceptor(this.onClose);

  @override
  ValueMatch matched(String key, Object? featureState) => ValueMatch.none;
  @override
  void close() => onClose();
}
