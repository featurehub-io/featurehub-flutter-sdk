// A connection that is replaced by another made with the same repository, closed
// first or still open, for the same one user (featurehub-protocol.yaml transport.replaced_connection
// and providers.context_change.single_context.one_user_enforced.afterwards;
// conformance replaced-connection, replaced-connection-carries-on,
// another-user-after-restart).
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart' show SSEResultState;
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

const _wait = Duration(seconds: 2);
const _passive = FeatureHubUpdateMode.passivePolling;

MappedContext _plan(String plan, {String? user = 'ling'}) =>
    mapEvaluationContext({'targetingKey': user, 'plan': plan});

class _Counting implements FeatureHubTransport {
  int closed = 0;

  @override
  Future<void> start() async {}

  @override
  Future<void> contextChanged() async {}

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async => closed++;
}

void main() {
  late HttpServer server;
  late ClientFeatureRepository repo;
  late List<HttpRequest> requests;

  /// Requests are answered with the plan's features, unless held.
  late bool hold;
  late bool serverEvaluated;
  late bool ownServer;

  Future<void> answer(HttpRequest request, String value, int version) async {
    final features = [
      {
        'id': '1',
        'key': 'tofu',
        'version': version,
        'type': 'STRING',
        'value': value,
      },
    ];
    request.response.write(
      jsonEncode(
        ownServer
            ? features
            : [
                {'id': 'env', 'features': features},
              ],
      ),
    );
    await request.response.close();
  }

  String? contextOf(HttpRequest request) =>
      request.headers.value('x-featurehub');

  setUp(() async {
    hold = false;
    ownServer = false;
    serverEvaluated = true;
    requests = [];
    repo = ClientFeatureRepository();
    addTearDown(repo.shutdown);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      requests.add(request);
      if (hold) return;
      // (paid's version is lower: it is still what the user now has)
      final paid = contextOf(request)?.contains('paid') ?? false;
      answer(request, paid ? 'mapo' : 'plain', paid ? 1 : 2);
    });
  });

  FeatureHubConnection connect({
    FeatureHubUpdateMode mode = _passive,
    Duration interval = const Duration(minutes: 1),
    bool own = false,
  }) {
    final url = 'http://127.0.0.1:${server.port}';
    final connection = FeatureHubConnection(
      host: own ? null : url,
      apiKey: own ? null : 'default/env/key${serverEvaluated ? '' : '*1'}',
      featuresUrl: own ? url : null,
      repository: repo,
      mode: mode,
      pollInterval: interval,
    );
    addTearDown(connection.close);
    return connection;
  }

  Future<void> until(bool Function() done) async {
    final watch = Stopwatch()..start();
    while (!done()) {
      if (watch.elapsed > _wait) fail('it did not happen');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  const settle = Duration(milliseconds: 60);

  for (final own in [false, true]) {
    group(own ? 'from your own server' : 'from FeatureHub', () {
      for (final status in [200, 403, if (!own) 236]) {
        for (final (late, closed) in [
          (false, true),
          (true, true),
          (false, false),
          (true, false),
        ]) {
          test('a $status to the one replaced ${closed ? '' : 'while open '}'
              'changes nothing, ${late ? 'after' : 'before'} the new '
              'one\'s', () async {
            hold = true;
            ownServer = own;
            final old = connect(own: own);
            old.start(context: _plan('free')).ignore();
            await until(() => requests.length == 1);
            if (closed) await old.close();

            final replacing = connect(
              own: own,
              mode: FeatureHubUpdateMode.activePolling,
            );
            replacing.start(context: _plan('free')).ignore();
            await until(() => requests.length == 2);

            Future<void> old_() async {
              requests[0].response.statusCode = status;
              await answer(requests[0], 'from the old one', 9);
              await Future<void>.delayed(settle);
              expect(repo.connectionFailed, false);
              expect(repo.environmentStale, false);
              expect(repo.getString('tofu'), late ? 'plain' : null);
            }

            if (!late) await old_();
            await answer(requests[1], 'plain', 1);
            await until(() => repo.readyness == Readyness.Ready);
            if (late) await old_();
            expect(repo.getString('tofu'), 'plain');
            expect(repo.readyness, Readyness.Ready);
          });
        }
      }
    });
  }

  for (final (evaluated, closed) in [
    (true, true),
    (false, true),
    (true, false),
    (false, false),
  ]) {
    test('the new one has the user\'s context, and carries on '
        '(${evaluated ? 'server' : 'client'}-evaluated, the first '
        '${closed ? 'closed' : 'open'})', () async {
      serverEvaluated = evaluated;
      final first = connect();
      await first.startAndWait(_wait, context: _plan('free'));
      if (closed) await first.close();

      final second = connect();
      await second.startAndWait(_wait);
      await until(() => requests.length == 2);
      await Future<void>.delayed(settle);
      expect(contextOf(requests[1]), contextOf(requests[0]));
      expect(contextOf(requests[1]), evaluated ? contains('ling') : isNull);

      // the same context is no change
      await second.setContext(_plan('free'), _wait);
      await second.refreshIfStale();
      expect(requests, hasLength(2));

      await second.setContext(_plan('paid'), _wait);
      expect(requests, hasLength(evaluated ? 3 : 2));
      if (evaluated) {
        expect(contextOf(requests[2]), contains('paid'));
        expect(repo.getString('tofu'), 'mapo');
      }
    });
  }

  for (final (name, change) in <(String, void Function(FeatureHubConnection))>[
    (
      'built',
      (_) {
        repo.clientContext.attr('plan', 'paid').build();
      },
    ),
    (
      'set on the closed one',
      (old) => old.setContext(_plan('paid'), _wait).ignore(),
    ),
    ('given to the new one', (_) {}),
  ]) {
    test('a plan changed while there is no connection, $name', () async {
      final first = connect();
      await first.startAndWait(_wait, context: _plan('free'));
      expect(repo.getString('tofu'), 'plain');
      await first.close();
      change(first);
      await Future<void>.delayed(settle);
      expect(requests, hasLength(1));

      hold = true;
      final second = connect();
      final ready = second.startAndWait(
        _wait,
        context: name == 'given to the new one' ? _plan('paid') : null,
      );
      await until(() => requests.length == 2);
      expect(contextOf(requests[1]), contains('paid'));
      // those held are the free plan's
      expect(repo.readyness, Readyness.Stale);
      expect(second.contextChangePending, true);
      await answer(requests[1], 'mapo', 1);
      expect(await ready, Readyness.Ready);
      expect(repo.getString('tofu'), 'mapo');
      await Future<void>.delayed(settle);
      expect(requests, hasLength(2));
    });
  }

  for (final status in [503, 403]) {
    test('a plan changed while there is no connection is not ready if its '
        'request gets a $status', () async {
      final first = connect();
      await first.startAndWait(_wait, context: _plan('free'));
      await first.close();
      repo.clientContext.attr('plan', 'paid').build();

      hold = true;
      final second = connect(interval: Duration.zero);
      final ready = second.startAndWait(_wait);
      await until(() => requests.length == 2);
      expect(contextOf(requests[1]), contains('paid'));
      requests[1].response.statusCode = status;
      await requests[1].response.close();
      expect(await ready, Readyness.Stale);
      expect(second.contextChangePending || second.contextUnavailable, true);
    });
  }

  for (final closed in [true, false]) {
    for (final full in [true, false]) {
      test(
        'what the one replaced ${closed ? '' : 'while open '}brought is not '
        'released after it (${full ? 'a full set' : 'one feature'})',
        () async {
          repo.catchAndReleaseMode = true;
          final old = connect();
          await old.startAndWait(_wait, context: _plan('free'));
          final update = {
            'id': '1',
            'key': 'tofu',
            'version': 9,
            'type': 'STRING',
            'value': 'from the old one',
          };
          if (full) {
            repo.notify(SSEResultState.features, [update]);
          } else {
            repo.notify(SSEResultState.feature, update);
          }
          repo.notify(SSEResultState.feature, {
            'id': '2',
            'key': 'chago',
            'version': 1,
            'type': 'STRING',
            'value': 'char-siu',
          }, source: 'a store');
          expect(repo.getString('tofu'), 'plain');
          if (closed) await old.close();

          hold = true;
          final replacing = connect(mode: FeatureHubUpdateMode.activePolling);
          replacing.start(context: _plan('free')).ignore();
          await until(() => requests.length == 2);
          await repo.release();
          expect(repo.getString('tofu'), 'plain');
          expect(repo.exists('chago'), false);

          await answer(requests[1], 'mapo', 3);
          await Future<void>.delayed(settle);
          expect(repo.getString('tofu'), 'plain');
          await repo.release();
          expect(repo.getString('tofu'), 'mapo');
        },
      );
    }
  }

  for (final (name, end)
      in <(String, Future<void> Function(FeatureHubConnection))>[
        ('it is open', (_) async {}),
        ('it is closed', (only) => only.close()),
        (
          'another cannot be made',
          (_) async => expect(
            () => FeatureHubConnection(
              repository: repo,
              transportFactory: (_) => throw StateError('chago'),
            ),
            throwsStateError,
          ),
        ),
      ]) {
    test('what is held back is released if nothing replaces the connection: '
        '$name', () async {
      repo.catchAndReleaseMode = true;
      final only = connect();
      await only.startAndWait(_wait, context: _plan('free'));
      for (final (id, key, source) in [
        ('1', 'tofu', featureHubEdgeSource),
        ('2', 'chago', 'a store'),
      ]) {
        repo.notify(SSEResultState.feature, {
          'id': id,
          'key': key,
          'version': 9,
          'type': 'STRING',
          'value': 'mapo',
        }, source: source);
      }
      await end(only);
      expect(repo.getString('tofu'), 'plain');
      await repo.release();
      expect(repo.getString('tofu'), 'mapo');
      expect(repo.getString('chago'), 'mapo');
    });
  }

  test('started again while the first start waits, with a context, it waits '
      'too (client-evaluated)', () async {
    serverEvaluated = false;
    hold = true;
    final connection = connect();
    final first = connection.startAndWait(_wait, context: _plan('free'));
    await until(() => requests.length == 1);
    final second = connection.startAndWait(_wait, context: _plan('paid'));
    await Future<void>.delayed(settle);
    await answer(requests[0], 'plain', 1);
    expect(await second, Readyness.Ready);
    expect(await first, Readyness.Ready);
    expect(requests, hasLength(1));
  });

  test('one replaced while open stops polling', () async {
    final transports = [_Counting(), _Counting()];
    final [first, second] = [
      for (final transport in transports)
        FeatureHubConnection(repository: repo, transport: transport),
    ];
    expect([for (final t in transports) t.closed], [1, 0]);
    // (closing the old one afterwards does not touch the new one)
    await first.close();
    expect(transports.last.closed, 0);
    await second.close();
    expect(transports.last.closed, 1);
  });

  test('a connection that cannot be made replaces nothing', () async {
    final transport = _Counting();
    final open = FeatureHubConnection(repository: repo, transport: transport);
    expect(
      () => FeatureHubConnection(
        repository: repo,
        transportFactory: (_) => throw StateError('chago'),
      ),
      throwsStateError,
    );
    expect(transport.closed, 0);
    await open.close();
  });

  group('another user', () {
    final refused = throwsA(isA<AnotherUserException>());

    test('is refused while it is closed, and by the next', () async {
      final first = connect();
      await first.startAndWait(_wait, context: _plan('free'));
      await first.close();

      Future<void> refusing(FeatureHubConnection connection) async {
        for (final user in ['orm', null]) {
          final other = _plan('free', user: user);
          await expectLater(connection.setContext(other, _wait), refused);
          repo.clientContext.clear();
          if (user != null) repo.clientContext.userKey(user);
          expect(repo.clientContext.build, refused);
        }
        expect(repo.readyness, Readyness.Ready);
        expect(repo.getString('tofu'), 'plain');
      }

      await refusing(first);
      for (final (user, known) in [
        ('orm', true),
        ('orm', false),
        (null, true),
        (null, false),
      ]) {
        final starting = connect();
        await expectLater(
          starting.start(
            context: _plan('paid', user: user),
            userKnown: known,
          ),
          refused,
        );
        expect(repo.readyness, Readyness.Ready);
        await starting.close();
      }
      expect(requests, hasLength(1));

      final second = connect();
      await second.startAndWait(_wait);
      await until(() => requests.length == 2);
      await Future<void>.delayed(settle);
      await refusing(second);
      expect(requests, hasLength(2));
      // the user's own plan may change
      expect(await second.setContext(_plan('paid'), _wait), Readyness.Ready);
      expect(repo.getString('tofu'), 'mapo');
    });

    test('is accepted with a client-evaluated key', () async {
      serverEvaluated = false;
      final first = connect();
      await first.startAndWait(_wait, context: _plan('free'));
      await first.close();
      await first.setContext(_plan('free', user: 'orm'), _wait);
      final second = connect();
      await second.startAndWait(_wait, context: _plan('free', user: 'orm'));
      repo.clientContext.clear().build();
    });

    test('is one whose key only looks the same', () async {
      final connection = connect();
      final composed = _plan('free', user: 'caf\u00e9');
      await connection.startAndWait(_wait, context: composed);
      await expectLater(
        connection.setContext(_plan('free', user: 'cafe\u0301'), _wait),
        refused,
      );
    });
  });
}
