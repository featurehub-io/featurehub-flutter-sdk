// With a server-evaluated key a provider that failed to start, and is
// initialised again with a new connection, is still for the same one user
// (featurehub-protocol.yaml
// providers.context_change.single_context.one_user_enforced.afterwards;
// conformance another-user-after-restart).
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart';
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:openfeature_dart_server_sdk/feature_provider.dart';
import 'package:test/test.dart';

EvaluationContext _context(String? user, [String plan = 'free']) =>
    EvaluationContext(attributes: {'targetingKey': ?user, 'plan': plan});

void main() {
  late List<String?> contexts;
  late int status;
  late HttpServer server;

  setUp(() async {
    contexts = [];
    status = 503;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      contexts.add(request.headers.value('x-featurehub'));
      request.response.statusCode = status;
      request.response.write('[]');
      request.response.close();
    });
  });

  FeatureHubProvider create({String apiKey = 'default/env/key'}) {
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: apiKey,
      mode: FeatureHubUpdateMode.passivePolling,
      pollInterval: Duration.zero,
      environment: const {},
    );
    addTearDown(provider.shutdownProvider);
    return provider;
  }

  Matcher fails(ErrorCode code) => throwsA(
    isA<ProviderException>()
        .having((e) => e.code, 'code', code)
        .having((e) => e.message, 'message', isNot(contains('ling')))
        .having((e) => e.message, 'message', isNot(contains('orm'))),
  );

  for (final (name, failure) in [('timed out', 503), ('was rejected', 403)]) {
    for (final how in ['initialisation', 'a resolution']) {
      test('one that $name refuses another user than $how\'s', () async {
        status = failure;
        final provider = create();
        final failed = fails(
          failure == 503 ? ErrorCode.GENERAL : ErrorCode.PROVIDER_FATAL,
        );
        await expectLater(
          provider.initializeProvider(
            _context(how == 'initialisation' ? 'ling' : null),
          ),
          failed,
        );
        if (how != 'initialisation') {
          final early = await provider.getStringFlag(
            'tofu',
            'uni',
            context: const {'targetingKey': 'ling', 'plan': 'free'},
          );
          expect(early.errorCode, ErrorCode.PROVIDER_NOT_READY);
        }
        final asked = contexts.length;

        for (final user in ['orm', null]) {
          await expectLater(
            provider.initializeProvider(_context(user)),
            fails(ErrorCode.INVALID_CONTEXT),
          );
          final result = await provider.getStringFlag(
            'tofu',
            'uni',
            context: {'targetingKey': ?user},
          );
          expect(result.value, 'uni');
          expect(result.errorCode, ErrorCode.INVALID_CONTEXT);
        }
        expect(contexts, hasLength(asked));

        // the user's own plan may change
        status = 200;
        await provider.initializeProvider(_context('ling', 'paid'));
        expect(contexts, hasLength(asked + 1));
        expect(contexts.last, 'plan=paid,userkey=ling');
      });
    }
  }

  test('one that nobody has used yet is still nobody\'s', () async {
    final provider = create();
    await expectLater(
      provider.initializeProvider(_context(null)),
      fails(ErrorCode.GENERAL),
    );
    status = 200;
    await provider.initializeProvider(_context(null));
    Future<ErrorCode?> resolveFor(String user) async =>
        (await provider.getStringFlag(
          'tofu',
          'uni',
          context: {'targetingKey': user},
        )).errorCode;
    expect(await resolveFor('ling'), ErrorCode.FLAG_NOT_FOUND);
    expect(await resolveFor('orm'), ErrorCode.INVALID_CONTEXT);
  });

  test('a second try after one that timed out has the plan of now', () async {
    final held = <HttpRequest>[];
    final slow = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => slow.close(force: true));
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

    slow.listen((request) {
      held.add(request);
      if (held.length > 1) answer(request, 'mapo', 1);
    });
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${slow.port}',
      apiKey: 'default/env/key',
      mode: FeatureHubUpdateMode.activePolling,
      pollInterval: const Duration(minutes: 1),
      waitForReady: const Duration(milliseconds: 200),
      environment: const {},
    );
    addTearDown(provider.shutdownProvider);
    await expectLater(
      provider.initializeProvider(_context('ling')),
      fails(ErrorCode.GENERAL),
    );
    await provider.initializeProvider(_context('ling', 'paid'));
    expect(
      [for (final r in held) r.headers.value('x-featurehub')],
      ['plan=free,userkey=ling', 'plan=paid,userkey=ling'],
    );
    // the first try's answer comes at last
    await answer(held.first, 'plain', 9);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    final result = await provider.getStringFlag(
      'tofu',
      'uni',
      context: const {'targetingKey': 'ling', 'plan': 'paid'},
    );
    expect(result.value, 'mapo');
    expect(held, hasLength(2));
  });

  test('a new provider takes the other user', () async {
    status = 200;
    await create().initializeProvider(_context('ling'));
    await create().initializeProvider(_context('orm'));
    expect(contexts, hasLength(2));
  });

  test('a client-evaluated key takes any number of users', () async {
    final provider = create(apiKey: 'default/env/key*1');
    await expectLater(
      provider.initializeProvider(_context('ling')),
      fails(ErrorCode.GENERAL),
    );
    status = 200;
    await provider.initializeProvider(_context('orm'));
  });
}
