// A provider given a connection whose user is already known, and one whose
// first contexts cannot be used (featurehub-protocol.yaml
// providers.context_change.single_context.one_user_enforced
// .known_before_initialisation; conformance user-known-before-initialisation).
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:featurehub_openfeatures_client_sdk/featurehub_openfeatures_client_sdk.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    show FeatureHubConnection, mapEvaluationContext;
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';
import 'package:test/test.dart';

const _key = 'default/env/key';
const _wait = Duration(seconds: 5);

/// For features that never come.
const _short = Duration(milliseconds: 300);

EvaluationContext _context(String? user, [String plan = 'free']) =>
    EvaluationContext(targetingKey: user, attributes: {'plan': plan});

void main() {
  late List<String?> contexts;
  late HttpServer server;
  late bool paidAnswers;

  setUp(() async {
    contexts = [];
    paidAnswers = true;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      final context = request.headers.value('x-featurehub');
      contexts.add(context);
      final paid = context?.contains('paid') ?? false;
      if (paid && !paidAnswers) return;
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
                'value': paid ? 'mapo' : 'plain',
              },
            ],
          },
        ]),
      );
      request.response.close();
    });
  });

  FeatureHubProvider create([
    FeatureHubConnection? given,
    Duration wait = _wait,
  ]) {
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: _key,
      waitForReady: wait,
      connectionFactory: given == null ? null : (_) => given,
    );
    addTearDown(provider.shutdown);
    return provider;
  }

  Object? resolve(FeatureHubProvider provider) {
    final result = provider.resolveStringValue('tofu', 'uni', _context(null));
    return result.errorCode ?? result.value;
  }

  Future<FeatureHubConnection> known(String how) async {
    final connection = FeatureHubConnection(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: _key,
      mode: FeatureHubUpdateMode.passivePolling,
      pollInterval: const Duration(minutes: 1),
    );
    final free = mapEvaluationContext({'targetingKey': 'ling', 'plan': 'free'});
    switch (how) {
      case 'built':
        connection.repository.clientContext
            .userKey('ling')
            .attr('plan', 'free')
            .build();
      case 'set':
        await connection.setContext(free, _wait);
      case 'started':
        await connection.startAndWait(_wait, context: free);
    }
    return connection;
  }

  for (final how in ['built', 'set', 'started']) {
    group('given a connection whose context is $how', () {
      for (final way in ['initialized', 'changed']) {
        test('any other user is refused until it is theirs, $way', () async {
          final provider = create(await known(how));
          final events = <ProviderEvent>[];
          provider.events.listen(events.add);
          final asked = contexts.length;
          Future<void> give(String? user) =>
              way == 'changed' && events.isNotEmpty
              ? provider.onContextChanged(_context(null), _context(user))
              : provider.initialize(_context(user));

          for (final user in ['orm', null]) {
            await give(user);
            expect(events.last.type, ProviderEventType.error);
            expect(events.last.errorCode, ErrorCode.invalidContext);
            expect(resolve(provider), ErrorCode.invalidContext);
          }
          expect(contexts, hasLength(asked));

          await give('ling');
          expect(resolve(provider), 'plain');
          expect(contexts, ['plan=free,userkey=ling']);
        });
      }

      test('the features held are not another plan\'s', () async {
        paidAnswers = false;
        final provider = create(await known(how), _short);
        final events = <ProviderEventType>[];
        provider.events.listen((e) => events.add(e.type));
        await provider.initialize(_context('ling', 'paid'));
        expect(events, [ProviderEventType.error]);
        expect(resolve(provider), ErrorCode.providerNotReady);
        expect(contexts.last, 'plan=paid,userkey=ling');
      });
    });
  }

  test('another user after an unusable context is still refused', () async {
    final provider = create(await known('built'));
    final unusable = EvaluationContext(
      targetingKey: 'ling',
      attributes: {
        'plan': {'chago': 'fiona'},
      },
    );
    await provider.initialize(unusable);
    await provider.onContextChanged(unusable, _context('orm'));
    expect(resolve(provider), ErrorCode.invalidContext);
    expect(contexts, isEmpty);
    await provider.onContextChanged(_context('orm'), _context('ling'));
    expect(resolve(provider), 'plain');
    expect(contexts, ['plan=free,userkey=ling']);
  });

  for (final way in ['initialized', 'changed']) {
    test('a usable context after two that are not starts it, $way', () async {
      final provider = create();
      final unusable = EvaluationContext(
        targetingKey: 'ling',
        attributes: {
          'plan': {'chago': 'fiona'},
        },
      );
      await provider.initialize(unusable);
      expect(resolve(provider), ErrorCode.invalidContext);
      for (final context in [unusable, _context('ling')]) {
        await (way == 'changed'
            ? provider.onContextChanged(unusable, context)
            : provider.initialize(context));
      }
      expect(resolve(provider), 'plain');
      expect(contexts, ['plan=free,userkey=ling']);
    });
  }

  test('it carries on with a connection that replaces its own', () async {
    final provider = create();
    await provider.initialize(_context('ling'));
    final replacing = FeatureHubConnection(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: _key,
      repository: provider.repository,
      mode: FeatureHubUpdateMode.passivePolling,
      pollInterval: const Duration(minutes: 1),
    );
    await replacing.startAndWait(_wait);
    // (it was ready with the features held)
    while (contexts.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await provider.onContextChanged(_context('ling'), _context('ling', 'paid'));
    expect(resolve(provider), 'mapo');
    expect(contexts, hasLength(3));
    await provider.shutdown();
    // (closed with the provider)
    await replacing.setContext(
      mapEvaluationContext({'targetingKey': 'ling', 'plan': 'free'}),
      _short,
    );
    expect(contexts, hasLength(3));
  });
}
