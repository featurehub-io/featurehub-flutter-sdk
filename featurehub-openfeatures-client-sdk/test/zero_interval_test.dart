// With a polling interval of 0 nothing asks again, so initialisation fails as
// soon as its only request has (featurehub-protocol.yaml
// providers.initialisation.only_request_failed; conformance
// initialisation-zero-interval).
@TestOn('vm')
library;

import 'dart:io';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_client_sdk/featurehub_openfeatures_client_sdk.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    as fh;
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';
import 'package:test/test.dart';

const _soon = Duration(seconds: 3);

void main() {
  for (final mode in [
    fh.FeatureHubUpdateMode.passivePolling,
    fh.FeatureHubUpdateMode.activePolling,
  ]) {
    for (final (kind, apiKey) in [
      ('server', 'default/env/key'),
      ('client', 'default/env/key*x'),
    ]) {
      test('${mode.name}, $kind-evaluated', () async {
        var requests = 0;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          requests++;
          request.response.statusCode = 503;
          await request.response.close();
        });
        final provider = FeatureHubProvider(
          host: 'http://127.0.0.1:${server.port}',
          apiKey: apiKey,
          mode: mode,
          pollInterval: Duration.zero,
          waitForReady: const Duration(seconds: 30),
        );
        addTearDown(provider.shutdown);
        final events = <ProviderEvent>[];
        final sub = provider.events.listen(events.add);
        addTearDown(sub.cancel);

        await provider
            .initialize(
              EvaluationContext(
                targetingKey: 'ling',
                attributes: const {'plan': 'free'},
              ),
            )
            .timeout(_soon);
        await pumpEventQueue();
        expect(requests, 1);
        expect(events.map((e) => e.type), [ProviderEventType.error]);
        expect(events.single.errorCode, isNot(ErrorCode.providerFatal));
        expect(events.single.message, isNot(contains('within')));

        // a store can still bring features
        provider.repository!.notify(SSEResultState.features, [
          FeatureState(
            id: '1',
            key: 'tofu',
            version: 1,
            type: FeatureValueType.STRING,
            value: 'stored',
          ),
        ]);
        await pumpEventQueue();
        expect(events.last.type, ProviderEventType.ready);
      });
    }
  }

  // polling_transport.passive_polling.awaiting_with_zero_interval;
  // conformance waiting-zero-interval
  for (final mode in [
    fh.FeatureHubUpdateMode.passivePolling,
    fh.FeatureHubUpdateMode.activePolling,
  ]) {
    test("the user's new plan is given up on once its request has failed "
        '(${mode.name})', () async {
      final plans = <String>[];
      var failing = true;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final header = request.headers.value('x-featurehub') ?? '';
        final plan = RegExp('plan=([a-z]+)').firstMatch(header)?[1] ?? 'none';
        plans.add(plan);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (failing && plan == 'paid') {
          request.response.statusCode = 503;
        } else {
          request.response.write(
            '[{"id":"env","features":[{"id":"1","key":"tofu","version":1,'
            '"type":"STRING","value":"for $plan"}]}]',
          );
        }
        await request.response.close();
      });
      final provider = FeatureHubProvider(
        host: 'http://127.0.0.1:${server.port}',
        apiKey: 'default/env/key',
        mode: mode,
        pollInterval: Duration.zero,
        waitForReady: const Duration(seconds: 30),
      );
      addTearDown(provider.shutdown);
      EvaluationContext on(String plan) =>
          EvaluationContext(targetingKey: 'ling', attributes: {'plan': plan});
      ResolutionDetails<String> tofu() =>
          provider.resolveStringValue('tofu', 'the default', on('paid'));

      await provider.initialize(on('free')).timeout(_soon);
      expect(tofu().value, 'for free');

      final change = provider.onContextChanged(on('free'), on('paid'));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(tofu().value, 'for free');
      // set again meanwhile: the same request
      final again = provider.onContextChanged(on('free'), on('paid'));
      await Future.wait([change, again]).timeout(_soon);
      expect(plans, ['free', 'paid']);
      expect(tofu().value, 'the default');
      expect(tofu().errorCode, ErrorCode.providerNotReady);

      // and again afterwards: a new one
      failing = false;
      final retry = provider.onContextChanged(on('free'), on('paid'));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(tofu().value, 'the default');
      await retry.timeout(_soon);
      expect(plans, ['free', 'paid', 'paid']);
      expect(tofu().value, 'for paid');
    });
  }
}
