// A provider given a connection whose user is already known, and one that is
// initialized again while it is running (featurehub-protocol.yaml
// providers.context_change.single_context.one_user_enforced
// .known_before_initialisation and .already_running; conformance
// user-known-before-initialisation, already-running).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    show FeatureHubConnection, mapEvaluationContext;
import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart';
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart';
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:openfeature_dart_server_sdk/feature_provider.dart';
import 'package:openfeature_dart_server_sdk/provider_lifecycle.dart';
import 'package:test/test.dart';

const _key = 'default/env/key';
const _wait = Duration(seconds: 5);

/// For features that never come.
const _short = Duration(milliseconds: 300);

EvaluationContext _context(String? user, [String? plan]) =>
    EvaluationContext(attributes: {'targetingKey': ?user, 'plan': ?plan});

void main() {
  late List<String?> contexts;
  late HttpServer server;

  /// The status the server answers with: null for no answer.
  late int? Function(String? context) status;

  /// What each answer waits for.
  late Future<void> answer;

  setUp(() async {
    contexts = [];
    status = (_) => 200;
    answer = Future.value();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final context = request.headers.value('x-featurehub');
      contexts.add(context);
      final code = status(context);
      if (code == null) return;
      await answer;
      final paid = context?.contains('paid') ?? false;
      request.response.statusCode = code;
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

  FeatureHubConnection connect({String apiKey = _key}) => FeatureHubConnection(
    host: 'http://127.0.0.1:${server.port}',
    apiKey: apiKey,
    mode: FeatureHubUpdateMode.passivePolling,
    pollInterval: const Duration(minutes: 1),
  );

  FeatureHubProvider create({
    FeatureHubConnection? given,
    String apiKey = _key,
    Duration wait = _wait,
    Duration interval = const Duration(minutes: 1),
  }) {
    final provider = FeatureHubProvider(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: apiKey,
      mode: FeatureHubUpdateMode.passivePolling,
      pollInterval: interval,
      waitForReady: wait,
      environment: const {},
      connectionFactory: given == null ? null : (_) => given,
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

  Future<Object?> resolve(
    FeatureHubProvider provider,
    String? user, [
    String plan = 'free',
  ]) async {
    final result = await provider.getStringFlag(
      'tofu',
      'uni',
      context: {'targetingKey': ?user, 'plan': plan},
    );
    return result.errorCode ?? result.value;
  }

  /// A connection for ling's plan free: its context built, its context set,
  /// or already running with the features.
  Future<FeatureHubConnection> known(String how) async {
    final connection = connect();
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
      test('it is for that user, with a context that has none', () async {
        final provider = create(given: await known(how));
        for (final global in [_context(null), _context(null, 'paid')]) {
          await provider.initializeProvider(global);
        }
        expect(await resolve(provider, 'ling'), 'plain');
        expect(await resolve(provider, 'orm'), ErrorCode.INVALID_CONTEXT);
        expect(await resolve(provider, null), ErrorCode.INVALID_CONTEXT);
        expect(contexts, ['plan=free,userkey=ling']);
      });

      test('another user is refused', () async {
        final connection = await known(how);
        final provider = create(given: connection);
        final asked = contexts.length;
        await expectLater(
          provider.initializeProvider(_context('orm', 'free')),
          fails(ErrorCode.INVALID_CONTEXT),
        );
        expect(await resolve(provider, 'orm'), isNot('plain'));
        expect(contexts, hasLength(asked));
        await expectLater(
          provider.initializeProvider(_context('orm', 'free')),
          fails(ErrorCode.INVALID_CONTEXT),
        );

        await provider.initializeProvider(_context('ling', 'free'));
        expect(provider.repository, same(connection.repository));
        expect(await resolve(provider, 'ling'), 'plain');
        expect(await resolve(provider, 'orm'), ErrorCode.INVALID_CONTEXT);
        expect(contexts, ['plan=free,userkey=ling']);
      });

      test('the features held are not another plan\'s', () async {
        status = (context) => context!.contains('paid') ? null : 200;
        final provider = create(given: await known(how), wait: _short);
        await expectLater(
          provider.initializeProvider(_context('ling', 'paid')),
          fails(ErrorCode.GENERAL),
        );
        expect(
          await resolve(provider, 'ling', 'paid'),
          ErrorCode.PROVIDER_NOT_READY,
        );
        expect(contexts.last, 'plan=paid,userkey=ling');
      });
    });
  }

  for (final waiting in [false, true]) {
    for (final plan in [null, 'free']) {
      test('given a connection started for nobody yet'
          '${waiting ? ', still waiting' : ''}, a global context with '
          '${plan == null ? 'nothing' : 'a plan'} does not say who the user '
          'is', () async {
        final connection = connect();
        final answering = Completer<void>();
        if (waiting) {
          answer = answering.future;
          connection.start().ignore();
        } else {
          await connection.startAndWait(_wait);
        }
        final provider = create(given: connection);
        final ready = provider.initializeProvider(_context(null, plan));
        answering.complete();
        await ready;
        expect(await resolve(provider, 'ling'), 'plain');
        expect(await resolve(provider, 'ling', 'paid'), 'mapo');
        expect(await resolve(provider, 'orm'), ErrorCode.INVALID_CONTEXT);
        expect(await resolve(provider, null), ErrorCode.INVALID_CONTEXT);
      });
    }
  }

  test('a connection never used is closed with the provider', () async {
    final connection = await known('built');
    final provider = create(given: connection);
    await expectLater(
      provider.initializeProvider(_context('orm')),
      fails(ErrorCode.INVALID_CONTEXT),
    );
    await provider.shutdownProvider();
    await connection.start();
    expect(contexts, isEmpty);
  });

  group('initialized again while running', () {
    for (final stale in [false, true]) {
      test('${stale ? 'and stale, ' : ''}it goes on as it was', () async {
        if (stale) status = (_) => 236;
        final provider = create();
        await provider.initializeProvider(_context('ling', 'free'));
        final repository = provider.repository;
        final events = <ProviderLifecycleEventType>[];
        provider.providerEvents.listen((e) => events.add(e.type));
        await pumpEventQueue();
        events.clear();

        await provider.initializeProvider(_context(null));
        await pumpEventQueue();
        expect(events, [
          ProviderLifecycleEventType.PROVIDER_READY,
          if (stale) ProviderLifecycleEventType.PROVIDER_STALE,
        ]);
        await expectLater(
          provider.initializeProvider(_context('orm', 'free')),
          fails(ErrorCode.INVALID_CONTEXT),
        );
        await provider.initializeProvider(_context('ling', 'free'));
        expect(provider.repository, same(repository));
        expect(await resolve(provider, 'ling'), 'plain');
        expect(await resolve(provider, 'orm'), ErrorCode.INVALID_CONTEXT);
        expect(contexts, ['plan=free,userkey=ling']);
      });
    }

    test('nobody known is still nobody', () async {
      final provider = create();
      await provider.initializeProvider(_context(null));
      await provider.initializeProvider(_context(null));
      expect(contexts, hasLength(1));
      expect(await resolve(provider, 'ling'), 'plain');
      expect(await resolve(provider, 'orm'), ErrorCode.INVALID_CONTEXT);
    });

    test('with a client-evaluated key it keeps its connection', () async {
      final provider = create(apiKey: '$_key*1');
      await provider.initializeProvider(_context('ling'));
      await provider.initializeProvider(_context('orm'));
      expect(contexts, hasLength(1));
    });
  });

  for (final how in ['built', 'set', 'started']) {
    for (final plan in ['paid', null]) {
      test('an anonymous user\'s context, $how, is kept only if the one '
          'given has nothing (plan $plan)', () async {
        final connection = connect();
        final free = mapEvaluationContext({'plan': 'free'});
        switch (how) {
          case 'built':
            connection.repository.clientContext.attr('plan', 'free').build();
          case 'set':
            await connection.setContext(free, _wait);
          case 'started':
            await connection.startAndWait(_wait, context: free);
        }
        final provider = create(given: connection);
        await provider.initializeProvider(_context(null, plan));
        expect(contexts.last, 'plan=${plan ?? 'free'}');
        expect(
          await resolve(provider, null, plan ?? 'free'),
          plan == null ? 'plain' : 'mapo',
        );
        expect(await resolve(provider, 'ling'), ErrorCode.INVALID_CONTEXT);
        expect(
          contexts,
          how == 'built' || plan == null ? hasLength(1) : hasLength(2),
        );
      });
    }
  }

  group('running, and its interval passed', () {
    setUp(enablePollingTestMode);
    const interval = Duration(milliseconds: 50);

    for (final apiKey in [_key, '$_key*1']) {
      final local = apiKey != _key;
      for (final late in [false, true]) {
        for (final state in ['open', 'closed', 'stopped for good']) {
          test('initializing it asks for nothing ($state'
              '${late ? ', its features late' : ''}'
              '${local ? ', client-evaluated' : ''})', () async {
            final connection = FeatureHubConnection(
              host: 'http://127.0.0.1:${server.port}',
              apiKey: apiKey,
              mode: FeatureHubUpdateMode.passivePolling,
              pollInterval: interval,
            );
            if (state == 'stopped for good') status = (_) => 236;
            final provider = create(
              given: connection,
              apiKey: apiKey,
              interval: interval,
              wait: late ? _short : _wait,
            );
            final answering = Completer<void>();
            if (late) {
              answer = answering.future;
              await expectLater(
                provider.initializeProvider(_context('ling', 'free')),
                fails(ErrorCode.GENERAL),
              );
              final ready = provider.providerEvents.firstWhere(
                (e) => e.type == ProviderLifecycleEventType.PROVIDER_READY,
              );
              answering.complete();
              await ready.timeout(_wait);
            } else {
              await provider.initializeProvider(_context('ling', 'free'));
            }
            if (state == 'closed') await connection.close();
            await Future<void>.delayed(interval * 3);

            await provider.initializeProvider(_context(null));
            // (the global context's, not the user's)
            await provider.initializeProvider(_context(null, 'paid'));
            await provider.initializeProvider(_context('ling', 'free'));
            if (local) {
              // (evaluated here: a context is only a flag read's own)
              await provider.initializeProvider(_context('ling', 'paid'));
              await provider.initializeProvider(_context('orm', 'free'));
            } else {
              await expectLater(
                provider.initializeProvider(_context('orm', 'free')),
                fails(ErrorCode.INVALID_CONTEXT),
              );
              if (state == 'open') {
                await provider.initializeProvider(_context('ling', 'paid'));
              }
            }
            await Future<void>.delayed(interval);
            expect(contexts, hasLength(1));
            expect(provider.repository, same(connection.repository));
            if (state == 'open' && !local) {
              expect(await resolve(provider, 'ling', 'paid'), 'mapo');
              expect(contexts.skip(1), ['plan=paid,userkey=ling']);
            } else {
              expect(await resolve(provider, 'ling'), 'plain');
              expect(contexts, hasLength(state == 'open' ? 2 : 1));
            }
          });
        }
      }
    }
  });

  test('it carries on with a connection that replaces its own', () async {
    final provider = create();
    await provider.initializeProvider(_context('ling', 'free'));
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
    expect(await resolve(provider, 'ling'), 'plain');
    expect(await resolve(provider, 'ling', 'paid'), 'mapo');
    expect(await resolve(provider, 'orm'), ErrorCode.INVALID_CONTEXT);
    expect(contexts, hasLength(3));
    await provider.shutdownProvider();
    // (closed with the provider)
    await replacing.setContext(
      mapEvaluationContext({'targetingKey': 'ling', 'plan': 'free'}),
      _short,
    );
    expect(contexts, hasLength(3));
  });
}
