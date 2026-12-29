// With a server-evaluated key a provider that failed to start, and is
// initialized again with a new connection, is still for the same one user
// (featurehub-protocol.yaml
// providers.context_change.single_context.one_user_enforced.afterwards;
// conformance another-user-after-restart).
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:featurehub_openfeatures_client_sdk/featurehub_openfeatures_client_sdk.dart';
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';
import 'package:test/test.dart';

void main() {
  test('one that was rejected refuses another user', () async {
    final contexts = <String?>[];
    var status = 403;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      contexts.add(request.headers.value('x-featurehub'));
      request.response.statusCode = status;
      request.response.write('[]');
      request.response.close();
    });
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key',
    );
    addTearDown(provider.shutdown);
    EvaluationContext context(String? user, String plan) =>
        EvaluationContext(targetingKey: user, attributes: {'plan': plan});
    String? resolve() => provider
        .resolveStringValue('tofu', 'uni', context(null, ''))
        .errorCode
        ?.name;

    await provider.initialize(context('ling', 'free'));
    expect(contexts, ['plan=free,userkey=ling']);
    status = 200;
    for (final user in ['orm', null]) {
      await provider.initialize(context(user, 'free'));
      expect(resolve(), ErrorCode.invalidContext.name);
    }
    expect(contexts, hasLength(1));

    // the user's own plan may change
    await provider.initialize(context('ling', 'paid'));
    expect(contexts.skip(1), ['plan=paid,userkey=ling']);
    expect(resolve(), ErrorCode.flagNotFound.name);
  });

  test('a second try after one that timed out has the plan of now', () async {
    final held = <HttpRequest>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    Future<void> answer(HttpRequest request, String value, int version) {
      request.response.write(
        jsonEncode([
          {
            'id': 'env',
            'features': [
              {
                'id': '1',
                'key': 'tofu',
                'version': version,
                'type': 'STRING',
                'value': value,
              },
            ],
          },
        ]),
      );
      return request.response.close();
    }

    server.listen((request) {
      held.add(request);
      if (held.length > 1) answer(request, 'mapo', 1);
    });
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'default/env/key',
      mode: FeatureHubUpdateMode.activePolling,
      waitForReady: const Duration(milliseconds: 200),
    );
    addTearDown(provider.shutdown);
    EvaluationContext plan(String plan) =>
        EvaluationContext(targetingKey: 'ling', attributes: {'plan': plan});
    final events = <ProviderEventType>[];
    provider.events.listen((e) => events.add(e.type));

    await provider.initialize(plan('free'));
    expect(events, [ProviderEventType.error]);
    await provider.initialize(plan('paid'));
    expect(events.last, ProviderEventType.ready);
    expect(
      [for (final r in held) r.headers.value('x-featurehub')],
      ['plan=free,userkey=ling', 'plan=paid,userkey=ling'],
    );
    // the first try's answer comes at last
    await answer(held.first, 'plain', 9);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(
      provider.resolveStringValue('tofu', 'uni', plan('paid')).value,
      'mapo',
    );
    expect(held, hasLength(2));
  });
}
