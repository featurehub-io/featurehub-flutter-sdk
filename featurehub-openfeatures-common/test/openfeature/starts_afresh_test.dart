// A connection that replaces one that had stopped for good is not stopped
// itself, and nobody is told of the old one after it (featurehub-protocol.yaml
// transport.replaced_connection.starts_afresh and
// repository.connection_events.still_true; conformance
// replaced-connection-starts-afresh, listeners-still-true and
// passive-read-as-a-request-ends).
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart' show SSEResultState;
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart';
import 'package:test/test.dart';

const _wait = Duration(seconds: 2);
const _settle = Duration(milliseconds: 60);

/// One user, whose plan changes.
MappedContext _plan(String plan) =>
    mapEvaluationContext({'targetingKey': 'ling', 'plan': plan});

Map<String, Object?> _tofu(String value, int version) => {
  'id': '1',
  'key': 'tofu',
  'version': version,
  'type': 'STRING',
  'value': value,
};

void main() {
  late HttpServer server;
  late ClientFeatureRepository repo;
  late List<String?> contexts;

  /// Answers in turn: 200 once they run out.
  late List<int> statuses;
  late Future<void> answer;

  /// Whether each answer has lower versions than the last.
  late bool falling;
  late List<Object> told;

  setUp(() async {
    contexts = [];
    statuses = [];
    told = [];
    _Eager._version = 0;
    falling = false;
    answer = Future.value();
    repo = ClientFeatureRepository();
    addTearDown(repo.shutdown);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final context = request.headers.value('x-featurehub');
      contexts.add(context);
      final status = statuses.isEmpty ? 200 : statuses.removeAt(0);
      final number = contexts.length;
      await answer;
      final streaming =
          request.headers.value('accept')?.contains('event-stream') ?? false;
      final features = [
        {
          'id': '1',
          'key': 'tofu',
          'version': falling ? 100 - number : number,
          'type': 'STRING',
          'value': '${RegExp('plan=([a-z]*)').firstMatch(context ?? '')?[1]}',
        },
      ];
      final response = request.response;
      if (streaming && status != 403) {
        response.bufferOutput = false;
        response.headers.contentType = ContentType('text', 'event-stream');
        response.write('event: features\ndata: ${jsonEncode(features)}\n\n');
        if (status == 236) {
          response.write('event: config\ndata: {"edge.stale": true}\n\n');
        }
        // (left open)
        await response.flush();
        return;
      }
      response.statusCode = status;
      response.write(
        jsonEncode([
          {'id': 'env', 'features': features},
        ]),
      );
      await response.close();
    });
  });

  FeatureHubConnection connect({
    FeatureHubUpdateMode mode = FeatureHubUpdateMode.passivePolling,
    Duration interval = const Duration(minutes: 1),
    String apiKey = 'default/env/key',
  }) {
    final connection = FeatureHubConnection(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: apiKey,
      repository: repo,
      mode: mode,
      pollInterval: interval,
    );
    addTearDown(connection.close);
    return connection;
  }

  void listen() {
    repo.connectionFailedStream.listen((v) => told.add('failed $v'));
    repo.environmentStaleStream.listen((v) => told.add('stale $v'));
    repo.readynessStream.listen(told.add);
  }

  /// Stopped by [status], with the free plan's features held.
  Future<FeatureHubConnection> stopped(
    int status, {
    FeatureHubUpdateMode mode = FeatureHubUpdateMode.passivePolling,
  }) async {
    final first = connect(mode: mode);
    if (status == 236) {
      statuses = [236];
      await first.startAndWait(_wait, context: _plan('free'));
    } else {
      await first.startAndWait(_wait, context: _plan('free'));
      repo.notify(SSEResultState.failure, null);
    }
    await Future<void>.delayed(_settle);
    expect(repo.readyness, Readyness.Stale);
    expect(repo.connectionFailed || repo.environmentStale, true);
    expect(contexts, hasLength(1));
    return first;
  }

  for (final closed in [false, true]) {
    for (final fails in [false, true]) {
      test('features only a store gave are not used for a plan changed since '
          'the connection ${closed ? 'was closed' : 'stopped'}'
          '${fails ? ', nor when the next request fails' : ''}', () async {
        statuses = [403, if (fails) 500];
        final first = connect();
        repo.notify(SSEResultState.features, [
          {
            'id': '1',
            'key': 'tofu',
            'version': 1,
            'type': 'STRING',
            'value': 'stored for free',
          },
        ], source: 'a-store');
        await first.startAndWait(_wait, context: _plan('free'));
        await repo.connectionFailedStream.firstWhere((failed) => failed);
        expect(repo.connectionFailed, true);
        expect(first.contextUnavailable, false);
        if (closed) await first.close();
        await first.setContext(_plan('paid'), _wait);
        expect(first.contextUnavailable, true);

        final second = connect();
        expect(second.contextChangePending, true);
        final started = second.startAndWait(
          fails ? const Duration(milliseconds: 300) : _wait,
          context: _plan('paid'),
        );
        expect(second.contextChangePending, true);
        await started;
        expect(second.contextChangePending, fails);
        if (!fails) expect(repo.feature('tofu').value, 'paid');
        expect(contexts.last, contains('paid'));
      });
    }
  }

  test(
    'features only a store gave stay in use for the plan they are for',
    () async {
      statuses = [403];
      final first = connect();
      repo.notify(SSEResultState.features, [
        {
          'id': '1',
          'key': 'tofu',
          'version': 1,
          'type': 'STRING',
          'value': 'stored for free',
        },
      ], source: 'a-store');
      await first.startAndWait(_wait, context: _plan('free'));
      await repo.connectionFailedStream.firstWhere((failed) => failed);
      final second = connect();
      expect(second.contextChangePending, false);
      expect(repo.feature('tofu').value, 'stored for free');
    },
  );

  test("a store's features, for the same plan, end the wait too", () async {
    await stopped(403);
    connect();
    expect(repo.readyness, Readyness.Stale);
    repo.notify(SSEResultState.features, [
      {
        'id': '1',
        'key': 'tofu',
        'version': 9,
        'type': 'STRING',
        'value': 'from another process',
      },
    ], source: 'a-store');
    expect(repo.readyness, Readyness.Ready);
    expect(repo.feature('tofu').value, 'from another process');
  });

  test('a plan changed, and changed back before the next connection starts, is '
      'the one it asks for', () async {
    final first = await stopped(403);
    await first.setContext(_plan('paid'), _wait);
    final second = connect();
    await second.setContext(_plan('free'), _wait);
    await second.startAndWait(_wait);
    expect(contexts.skip(1), everyElement(contains('plan=free')));
    expect(contexts.length, greaterThan(1));
    expect(repo.readyness, Readyness.Ready);
    expect(repo.feature('tofu').value, 'free');
  });

  for (final status in [403, 236]) {
    for (final changedWith in ['the first', 'the first closed', 'the second']) {
      test('a plan changed after a $status, with $changedWith, has its '
          'features used whatever their versions', () async {
        falling = true;
        final first = await stopped(status);
        final held = repo.feature('tofu').version!;
        if (changedWith == 'the first closed') await first.close();
        if (changedWith != 'the second') {
          await first.setContext(_plan('paid'), _wait);
        }
        final second = connect();
        await second.startAndWait(
          _wait,
          context: changedWith == 'the second' ? _plan('paid') : null,
        );
        expect(repo.getString('tofu'), 'paid');
        expect(repo.feature('tofu').version, lessThan(held));
        expect(contexts.last, 'plan=paid,userkey=ling');
      });
    }

    for (final mode in FeatureHubUpdateMode.values) {
      for (final closed in [true, false]) {
        test('stopped by a $status, one ${mode.name} in its place starts '
            'afresh (${closed ? 'closed' : 'open'})', () async {
          final first = await stopped(status, mode: mode);
          if (closed) await first.close();
          expect(repo.connectionFailed || repo.environmentStale, true);
          listen();
          await pumpEventQueue();
          told.clear();

          final answering = Completer<void>();
          answer = answering.future;
          final second = connect(mode: mode);
          expect(repo.connectionFailed, false);
          expect(repo.environmentStale, false);
          expect(repo.readyness, Readyness.Stale);
          // (they are the user's own)
          expect(second.contextChangePending, false);
          expect(second.contextUnavailable, false);
          expect(repo.getString('tofu'), 'free');
          final ready = second.startAndWait(_wait);
          await Future<void>.delayed(_settle);
          expect(repo.readyness, Readyness.Stale);
          answering.complete();
          expect(await ready, Readyness.Ready);
          await pumpEventQueue();
          expect(told, [
            status == 403 ? 'failed false' : 'stale false',
            Readyness.Ready,
          ]);

          expect(
            await second.setContext(_plan('paid'), _wait),
            Readyness.Ready,
          );
          expect(repo.getString('tofu'), 'paid');
          expect(contexts, [
            'plan=free,userkey=ling',
            'plan=free,userkey=ling',
            'plan=paid,userkey=ling',
          ]);
        });

        test('a plan changed after a $status is what one ${mode.name} asks '
            'for (${closed ? 'closed' : 'open'})', () async {
          final first = await stopped(status, mode: mode);
          await first.setContext(_plan('paid'), _wait);
          await Future<void>.delayed(_settle);
          expect(contexts, hasLength(1));
          expect(first.contextUnavailable, true);
          if (closed) await first.close();

          final answering = Completer<void>();
          answer = answering.future;
          final second = connect(mode: mode);
          // those held are the free plan's
          expect(second.contextChangePending, true);
          final ready = second.startAndWait(_wait);
          await Future<void>.delayed(_settle);
          expect(second.contextChangePending, true);
          answering.complete();
          expect(await ready, Readyness.Ready);
          expect(repo.getString('tofu'), 'paid');
          expect(contexts.skip(1), ['plan=paid,userkey=ling']);
        });
      }
    }

    test('only closing after a $status clears nothing, nor does one that '
        'cannot be made', () async {
      final first = await stopped(status);
      await first.close();
      expect(
        () => FeatureHubConnection(
          repository: repo,
          transportFactory: (_) => throw StateError('chago'),
        ),
        throwsStateError,
      );
      expect(
        () => connect(interval: const Duration(seconds: -1)),
        throwsArgumentError,
      );
      expect(repo.connectionFailed, status == 403);
      expect(repo.environmentStale, status == 236);
      expect(repo.readyness, Readyness.Stale);
    });

    test('in catch and release mode, after a $status, the features held back '
        'make it Ready', () async {
      repo.catchAndReleaseMode = true;
      await stopped(status);
      final second = connect();
      expect(await second.startAndWait(_wait), Readyness.Ready);
      await repo.release();
      expect(repo.feature('tofu').version, 2);
    });
  }

  test('a plan changed once stopped is the one the new connection knows it '
      'asked for', () async {
    final first = await stopped(403);
    await first.setContext(_plan('paid'), _wait);
    final second = connect();
    await second.startAndWait(_wait);
    expect(second.isCurrentContext(_plan('paid')), true);
    await second.setContext(_plan('paid'), _wait);
    expect(contexts, hasLength(2));
    // the free plan's features are not held any more
    await second.setContext(_plan('free'), _wait);
    expect(contexts, hasLength(3));
    expect(repo.getString('tofu'), 'free');
  });

  for (final when in ['while', 'after']) {
    test('a plan changed through the old connection $when it is replaced goes '
        'to the new one', () async {
      final first = await stopped(403);
      final changes = <Future<void>>[];
      final second = FeatureHubConnection(
        repository: repo,
        transportFactory: (target) {
          if (when == 'while') {
            changes.add(first.setContext(_plan('paid'), _wait));
          }
          return FeatureHubPollingTransport(
            FeatureHubTransportTarget(
              repository: target.repository,
              host: 'http://127.0.0.1:${server.port}',
              apiKey: 'default/env/key',
              mode: FeatureHubUpdateMode.passivePolling,
              pollInterval: const Duration(minutes: 1),
              sendsContext: true,
            ),
          );
        },
      );
      addTearDown(second.close);
      await second.startAndWait(_wait);
      if (when == 'after') await first.setContext(_plan('paid'), _wait);
      await Future.wait(changes);
      expect(repo.getString('tofu'), 'paid');
      expect(repo.readyness, Readyness.Ready);
      expect(second.isCurrentContext(_plan('paid')), true);
      expect(contexts.last, 'plan=paid,userkey=ling');
      expect(contexts, hasLength(when == 'while' ? 2 : 3));
    });
  }

  for (final stale in [false, true]) {
    test('what a transport reports while it is made is of the new connection '
        '(${stale ? 'stale' : 'failed'})', () async {
      await stopped(403);
      listen();
      await pumpEventQueue();
      told.clear();
      final second = FeatureHubConnection(
        repository: repo,
        transportFactory: (target) {
          stale
              ? target.repository.markEnvironmentStale()
              : target.repository.notify(SSEResultState.failure, null);
          return _Idle();
        },
      );
      addTearDown(second.close);
      expect(repo.connectionFailed, !stale);
      expect(repo.environmentStale, stale);
      expect(repo.readyness, Readyness.Stale);
      await pumpEventQueue();
      expect(
        told,
        containsAllInOrder(['failed false', if (!stale) 'failed true']),
      );
      expect(told, contains(stale ? 'stale true' : 'failed true'));
    });
  }

  test('nor does one that reports a failure, and then cannot be made, change '
      'anything', () async {
    final first = connect();
    await first.startAndWait(_wait, context: _plan('free'));
    expect(
      () => FeatureHubConnection(
        repository: repo,
        transportFactory: (target) {
          target.repository.notify(SSEResultState.failure, null);
          throw StateError('chago');
        },
      ),
      throwsStateError,
    );
    expect(repo.connectionFailed, false);
    expect(repo.readyness, Readyness.Ready);
  });

  // an application may give the same transport each time
  for (final closed in ['before', 'by being replaced', 'again afterwards']) {
    test('a transport used again, its first connection closed $closed, still '
        'brings features', () async {
      final transport = _Reused();
      FeatureHubConnection again() => FeatureHubConnection(
        repository: repo,
        transportFactory: (target) => transport..target = target,
      );
      final first = again();
      expect(await first.startAndWait(_wait), Readyness.Ready);
      if (closed == 'before') await first.close();
      final second = again();
      addTearDown(second.close);
      expect(await second.startAndWait(_wait), Readyness.Ready);
      if (closed == 'again afterwards') await first.close();
      transport.send('mapo');
      expect(repo.getString('tofu'), 'mapo');
      await second.setContext(_plan('paid'), _wait);
      expect(repo.getString('tofu'), 'paid');
      await second.close();
      expect(transport.open, false);
    });
  }

  // the context is recorded by the time a transport is made with it
  for (final changed in [false, true]) {
    for (final closed in [false, true]) {
      for (final given in [false, true]) {
        test('what an application\'s transport brings for the context it was '
            'made with is used (plan ${changed ? '' : 'not '}changed since, '
            '${closed ? 'closed' : 'open'}, context ${given ? '' : 'not '}'
            'given again)', () async {
          final made = <_Eager>[];
          FeatureHubConnection again() => FeatureHubConnection(
            repository: repo,
            transportFactory: (target) {
              made.add(_Eager(target));
              return made.last;
            },
          );
          final first = again();
          await first.setContext(_plan('free'), Duration.zero);
          made.last.receiver = made.last.take();
          await first.startAndWait(_wait);
          expect(repo.getString('tofu'), 'free');
          repo.notify(SSEResultState.failure, null);
          final plan = changed ? 'paid' : 'free';
          if (changed) await first.setContext(_plan(plan), _wait);
          if (closed) await first.close();

          final second = again();
          addTearDown(second.close);
          expect(made.last.receiver.contextHeader, 'plan=$plan,userkey=ling');
          expect(
            await second.startAndWait(
              _wait,
              context: given ? _plan(plan) : null,
            ),
            Readyness.Ready,
          );
          expect(repo.getString('tofu'), plan);
          expect(repo.feature('tofu').version, 2);
        });
      }
    }
  }

  for (final started in ['before', 'after']) {
    test('replaced again by a listener told of it, $started it is started: the '
        'newest has the context, the changes and the reads', () async {
      statuses = [403];
      final first = connect();
      await first.startAndWait(_wait, context: _plan('free'));
      expect(repo.readyness, Readyness.Failed);
      late FeatureHubConnection newest;
      repo.readynessStream.where((r) => r == Readyness.NotReady).take(1).listen(
        (_) {
          newest = connect(interval: const Duration(seconds: 5));
          newest.start();
        },
      );
      final mode = FeatureHubUpdateMode.activePolling;
      final second = connect(mode: mode);
      if (started == 'after') await pumpEventQueue();
      await second.startAndWait(_wait, context: _plan('paid'));
      await Future<void>.delayed(_settle);
      expect(FeatureHubConnection.openFor(repo), newest);
      expect(repo.readyness, Readyness.Ready);
      expect(repo.getString('tofu'), 'paid');
      expect(newest.isCurrentContext(_plan('paid')), true);
      for (final old in [first, second]) {
        final plan = old == first ? 'gold' : 'free';
        await old.setContext(_plan(plan), _wait);
        expect(repo.getString('tofu'), plan);
        expect(contexts.last, 'plan=$plan,userkey=ling');
      }
    });
  }

  for (final held in [true, false]) {
    test('an application\'s own, whose first attempt fails, is told the '
        'context again (${held ? 'with' : 'before any'} features)', () async {
      final FeatureHubConnection first;
      if (held) {
        first = await stopped(403);
      } else {
        statuses = [403];
        first = connect();
        await first.startAndWait(_wait, context: _plan('free'));
      }
      await first.setContext(_plan('paid'), _wait);
      final transport = _FailsFirst(changes: held ? 1 : 0);
      final second = FeatureHubConnection(
        repository: repo,
        transportFactory: (target) => transport..target = target,
      );
      addTearDown(second.close);
      await expectLater(second.startAndWait(_wait), throwsStateError);
      expect(repo.readyness, held ? Readyness.Stale : Readyness.NotReady);
      expect(await second.setContext(_plan('paid'), _wait), Readyness.Ready);
      expect(repo.getString('tofu'), 'paid');
    });
  }

  test('a plan changed and changed back while it is stopped is asked for once, '
      'and those held are its own', () async {
    final first = await stopped(403);
    await first.setContext(_plan('paid'), _wait);
    await first.setContext(_plan('free'), _wait);
    final second = connect();
    expect(second.contextChangePending, false);
    expect(await second.startAndWait(_wait), Readyness.Ready);
    expect(contexts.skip(1), ['plan=free,userkey=ling']);
    expect(repo.getString('tofu'), 'free');
    await second.setContext(_plan('paid'), _wait);
    expect(repo.getString('tofu'), 'paid');
  });

  // conformance: replaced-while-being-made
  for (final same in [false, true]) {
    test(
      'one that fails while it is made, and is replaced by a listener, is '
      'closed${same ? ', unless its transport is used again' : ''}',
      () async {
        final first = connect();
        await first.startAndWait(_wait, context: _plan('free'));
        final older = _Reused()..open = true;
        final newer = same ? older : _Reused();
        late FeatureHubConnection newest;
        repo.connectionFailedStream.where((f) => f).take(1).listen((_) {
          newest = FeatureHubConnection(
            repository: repo,
            transportFactory: (target) => newer..target = target,
          );
        });
        FeatureHubConnection(
          repository: repo,
          transportFactory: (target) {
            target.repository.notify(SSEResultState.failure, null);
            return older..target = target;
          },
        );
        await pumpEventQueue();
        addTearDown(newest.close);
        expect(FeatureHubConnection.openFor(repo), newest);
        expect(repo.connectionFailed, false);
        expect(older.open, same);
        await newest.startAndWait(_wait);
        expect(newer.open, true);
        await first.setContext(_plan('paid'), _wait);
        expect(repo.getString('tofu'), 'paid');
      },
    );
  }

  test(
    'one that brings features and then cannot be made changes nothing',
    () async {
      await stopped(403);
      expect(
        () => FeatureHubConnection(
          repository: repo,
          transportFactory: (target) {
            target.repository.notify(SSEResultState.features, [
              _tofu('mapo', 9),
            ]);
            throw StateError('chago');
          },
        ),
        throwsStateError,
      );
      expect(repo.connectionFailed, true);
      expect(repo.readyness, Readyness.Stale);
      expect(repo.getString('tofu'), 'free');
    },
  );

  for (final released in [false, true]) {
    test('features held back by one that is replaced do not make it Ready'
        '${released ? ', but released ones do' : ''}', () async {
      repo.catchAndReleaseMode = true;
      await stopped(403);
      final second = connect();
      expect(await second.startAndWait(_wait), Readyness.Ready);
      if (released) await repo.release();
      final third = connect();
      expect(repo.readyness, released ? Readyness.Ready : Readyness.Stale);
      expect(await third.startAndWait(_wait), Readyness.Ready);
      await repo.release();
      await Future<void>.delayed(_settle);
      await repo.release();
      expect(repo.feature('tofu').version, 3);
    });
  }

  for (final caught in [false, true]) {
    test('features a store brings after it is rejected make its replacement '
        'Stale${caught ? ', in catch and release mode' : ''}', () async {
      repo.catchAndReleaseMode = caught;
      statuses = [403];
      final first = connect();
      await first.startAndWait(_wait, context: _plan('free'));
      listen();
      await pumpEventQueue();
      repo.notify(SSEResultState.features, [
        _tofu('stored', 0),
      ], source: 'fiona-store');
      expect(repo.readyness, Readyness.Failed);
      final second = connect();
      expect(repo.readyness, Readyness.Stale);
      expect(repo.getString('tofu'), 'stored');
      expect(await second.startAndWait(_wait), Readyness.Ready);
      expect(repo.getString('tofu'), 'free');
      await pumpEventQueue();
      expect(told.whereType<Readyness>(), [
        Readyness.Failed,
        Readyness.Stale,
        Readyness.Ready,
      ]);
    });
  }

  // conformance: transport-context-again
  test('a transport that fails when told the context is told it again when it '
      'is next given, not before', () async {
    final transport = _FailsFirst(changes: 1, starts: true);
    final connection = FeatureHubConnection(
      repository: repo,
      transportFactory: (target) => transport..target = target,
    );
    addTearDown(connection.close);
    await connection.startAndWait(_wait, context: _plan('free'));
    await expectLater(
      connection.setContext(_plan('paid'), _wait),
      throwsStateError,
    );
    await connection.refreshIfStale();
    await connection.setContext(_plan('paid'), Duration.zero, askAgain: false);
    expect(transport.told, 1);
    expect(repo.readyness, Readyness.Stale);
    expect(await connection.setContext(_plan('paid'), _wait), Readyness.Ready);
    expect(repo.getString('tofu'), 'paid');
    await connection.setContext(_plan('gold'), _wait);
    expect(repo.getString('tofu'), 'gold');
    expect(transport.told, 3);
  });

  for (final own in [false, true]) {
    for (final since in ['the start', 'a change of plan']) {
      test('with a store\'s features, the same context given again asks once '
          'more after its request failed, since $since '
          '(${own ? 'an application\'s own' : 'an interval of 0'})', () async {
        final transport = _FailsFirst(changes: 1, starts: since != 'the start');
        final connection = own
            ? FeatureHubConnection(
                repository: repo,
                transportFactory: (target) => transport..target = target,
              )
            : connect(interval: Duration.zero);
        addTearDown(connection.close);
        int asked() => own ? transport.told : contexts.length;
        void store() => repo.notify(SSEResultState.features, [
          _tofu('stored', 0),
        ], source: 'fiona-store');

        if (since == 'the start') {
          transport.changes = 0;
          statuses = [503];
          store();
          await connection
              .startAndWait(_wait, context: _plan('paid'))
              .catchError((_) => Readyness.Ready);
          await Future<void>.delayed(_settle);
        } else {
          await connection.startAndWait(_wait, context: _plan('free'));
          statuses = [503];
          await connection
              .setContext(_plan('paid'), _settle)
              .catchError((_) => Readyness.Stale);
          store();
        }
        final before = asked();
        expect(repo.readyness, Readyness.Ready);
        expect(repo.getString('tofu'), 'stored');
        // a flag being read is not the application asking
        await connection.setContext(_plan('paid'), _wait, askAgain: false);
        expect(asked(), before);

        final answering = Completer<void>();
        answer = answering.future;
        expect(
          await connection.setContext(_plan('paid'), _wait),
          Readyness.Ready,
        );
        if (!own) expect(repo.getString('tofu'), 'stored');
        answering.complete();
        await Future<void>.delayed(_settle);
        expect(asked(), before + 1);
        expect(repo.getString('tofu'), 'paid');
        await connection.setContext(_plan('paid'), _wait);
        await Future<void>.delayed(_settle);
        expect(asked(), before + 1);
      });
    }
  }

  for (final before in ['nothing', 'one that works', 'one that stopped']) {
    for (final fails in [
      'no request',
      'the start',
      'the start, which has '
          'brought features',
    ]) {
      test('an application\'s own in place of $before, with $fails failing, is '
          'told the same context until it has answered', () async {
        if (before == 'one that works') {
          await connect().startAndWait(_wait, context: _plan('free'));
        } else if (before == 'one that stopped') {
          await stopped(403);
        }
        final transport = _FailsFirst(
          changes: 0,
          starts: fails == 'no request',
          brings: fails.endsWith('features'),
        );
        final connection = FeatureHubConnection(
          repository: repo,
          transportFactory: (target) => transport..target = target,
        );
        addTearDown(connection.close);
        await connection
            .startAndWait(_settle, context: _plan('free'))
            .catchError((_) => Readyness.Stale);
        Future<void> again() async {
          await connection.setContext(_plan('free'), _wait);
          await pumpEventQueue();
        }

        final asks = fails == 'the start' ? 1 : 0;
        await again();
        expect(transport.told, asks);
        expect(repo.readyness, Readyness.Ready);
        await again();
        await again();
        expect(transport.told, asks);
      });
    }
  }

  // repository.connection_events.superseded: Dart tells listeners later, so
  // nothing replaces a connection while its transport is created, but one that
  // is still starting can be
  for (final clientEvaluated in [false, true]) {
    for (final report in ['features', 'a rejection', 'a stale environment']) {
      for (final same in [false, true]) {
        test('$report of a connection replaced as it starts '
            '${same ? 'counts if both use one transport' : 'is ignored'}'
            '${clientEvaluated ? ' (client-evaluated)' : ''}', () async {
          final older = _Reused();
          final newer = same ? older : _Reused();
          late FeatureHubReceiver late;
          FeatureHubConnection using(_Reused transport) {
            final connection = FeatureHubConnection(
              repository: repo,
              // (its features are for no one's context in particular)
              host: clientEvaluated ? 'http://127.0.0.1:1' : null,
              apiKey: clientEvaluated ? 'default/env/key*x' : null,
              transportFactory: (target) => transport..target = target,
            );
            addTearDown(connection.close);
            return connection;
          }

          final first = using(older);
          await first.startAndWait(_wait, context: _plan('free'));
          late = older.target.receiver(forContext: older.target.contextHeader);
          await using(newer).startAndWait(_wait);
          expect(repo.readyness, Readyness.Ready);

          switch (report) {
            case 'features':
              late.notify(SSEResultState.features, [_tofu('mapo', 90)]);
            case 'a rejection':
              late.notify(SSEResultState.failure, null);
            default:
              late.markEnvironmentStale();
          }
          expect(late.isCurrent, same);
          expect(
            repo.getString('tofu') == 'mapo',
            same && report == 'features',
          );
          expect(repo.connectionFailed, same && report == 'a rejection');
          expect(
            repo.environmentStale,
            same && report == 'a stale environment',
          );
        });
      }
    }
  }

  test('a listener that replaces it several times leaves only the newest '
      'open', () async {
    await connect().startAndWait(_wait, context: _plan('free'));
    final made = <_Reused>[];
    repo.connectionFailedStream.where((f) => f).listen((_) {
      if (made.isNotEmpty) return;
      for (var i = 0; i < 3; i++) {
        final transport = _Reused();
        made.add(transport);
        final connection = FeatureHubConnection(
          repository: repo,
          transportFactory: (target) => transport..target = target,
        );
        addTearDown(connection.close);
        connection.start();
      }
    });
    repo.notify(SSEResultState.failure, null);
    await pumpEventQueue();
    expect(made.map((t) => t.open), [false, false, true]);
    expect(repo.readyness, Readyness.Ready);
    expect(repo.connectionFailed, false);
  });

  test('a listener told of features may change the plan, once the interval has '
      'passed', () async {
    enablePollingTestMode();
    const interval = Duration(milliseconds: 50);
    final connection = connect(interval: interval);
    await connection.startAndWait(_wait, context: _plan('free'));
    Future<Readyness>? change;
    final sub = repo.featuresChangedStream.listen((_) async {
      if (change != null) return;
      await Future<void>.delayed(interval * 2);
      change ??= connection.setContext(_plan('paid'), _wait);
      await change;
      await connection.refreshIfStale();
    });
    addTearDown(sub.cancel);
    await Future<void>.delayed(interval * 2);
    await connection.refreshIfStale().timeout(_wait);
    await Future<void>.delayed(interval * 4);
    expect(await change!.timeout(_wait), Readyness.Ready);
    expect(repo.getString('tofu'), 'paid');
    expect(contexts.where((c) => c!.contains('paid')), isNotEmpty);
    expect(contexts.last, 'plan=paid,userkey=ling');
  });

  test('a listener that never finishes keeps nothing from a provider\'s '
      'tracker', () async {
    await connect().startAndWait(_wait, context: _plan('free'));
    final never = Completer<void>().future;
    for (final stream in [
      repo.connectionFailedStream,
      repo.readynessStream,
      repo.featuresChangedStream,
    ]) {
      stream.listen((_) async => never);
      // (paused for good at its first event)
      () async {
        await for (final _ in stream) {
          await never;
        }
      }().ignore();
    }
    await pumpEventQueue();
    final tracker = ProviderStateTracker(
      repo,
      onStale: told.add,
      onFlagsChanged: told.addAll,
    );
    addTearDown(tracker.cancel);
    repo.notify(SSEResultState.features, [_tofu('mapo', 9)]);
    repo.notify(SSEResultState.failure, null);
    await pumpEventQueue();
    expect(told, unorderedEquals(['tofu', StaleCause.connectionFailed]));
  });

  for (final mode in FeatureHubUpdateMode.values) {
    for (final own in [false, true]) {
      for (final slow in [false, true]) {
        test('a listener told that the plan is changing changes it again: the '
            'older one is not asked for after it, nor used (${mode.name}'
            '${own ? ', a transport of its own' : ''}'
            '${slow ? ', slow answers' : ''})', () async {
          final transport = _Reused();
          final connection = own
              ? FeatureHubConnection(
                  repository: repo,
                  transportFactory: (target) => transport..target = target,
                )
              : connect(mode: mode);
          addTearDown(connection.close);
          await connection.startAndWait(_wait, context: _plan('free'));
          await pumpEventQueue();
          final values = <String?>[];
          repo.featuresChangedStream.listen(
            (_) => values.add(repo.getString('tofu')),
          );
          Future<Readyness>? again;
          repo.readynessStream.where((r) => r == Readyness.Stale).listen((_) {
            again ??= connection.setContext(_plan('gold'), _wait);
          });
          final answers = Completer<void>();
          if (slow) answer = answers.future;
          final change = connection.setContext(_plan('paid'), _wait);
          await Future<void>.delayed(_settle);
          answers.complete();
          await change;
          expect(again, isNotNull);
          expect(await again, Readyness.Ready);
          await Future<void>.delayed(_settle);
          expect(repo.getString('tofu'), 'gold');
          expect(connection.isCurrentContext(_plan('gold')), true);
          expect(values.last, 'gold');
          if (slow && !own) expect(values, isNot(contains('paid')));
          if (!own) {
            expect(contexts.last, 'plan=gold,userkey=ling');
            expect(contexts.where((c) => c!.contains('gold')), hasLength(1));
          }
        });
      }
    }
  }

  test('a context handler that changes the plan again: no other handler is '
      'told of the older plan after the newer one', () async {
    final context = repo.clientContext;
    final heard = <String?>[];
    await context.registerChangeHandler((header) async {
      if (header == 'plan=paid') context.attr('plan', 'gold').build();
    });
    await context.registerChangeHandler((header) async => heard.add(header));
    heard.clear();
    context.attr('plan', 'paid').build();
    expect(heard, ['plan=gold']);
  });

  test('a context handler that changes the plan again on the connection: the '
      'newer one is asked for once, the older not at all', () async {
    final connection = connect();
    await connection.startAndWait(_wait, context: _plan('free'));
    Future<Readyness>? again;
    await repo.clientContext.registerChangeHandler((header) async {
      if (header!.contains('paid')) {
        again = connection.setContext(_plan('gold'), _wait);
      }
    });
    expect(await connection.setContext(_plan('paid'), _wait), Readyness.Ready);
    await again;
    expect(repo.getString('tofu'), 'gold');
    expect(contexts, ['plan=free,userkey=ling', 'plan=gold,userkey=ling']);
  });

  test(
    'a context handler that changes the plan again: a transport of its own is '
    'told of the newer one, once',
    () async {
      final transport = _ChangesAgain();
      final connection = FeatureHubConnection(
        repository: repo,
        transportFactory: (target) => transport..target = target,
      );
      addTearDown(connection.close);
      await connection.startAndWait(_wait, context: _plan('free'));
      await repo.clientContext.registerChangeHandler((header) async {
        if (header!.contains('paid')) {
          connection.setContext(_plan('gold'), _wait).ignore();
        }
      });
      await connection.setContext(_plan('paid'), _wait);
      expect(transport.plans, ['gold']);
      expect(repo.getString('tofu'), 'gold');
    },
  );

  test('a plan changed again by a transport being told of a change, which then '
      'throws: the older change waits for the newer one', () async {
    final transport = _ChangesAgain();
    final connection = FeatureHubConnection(
      repository: repo,
      transportFactory: (target) => transport..target = target,
    );
    addTearDown(connection.close);
    await connection.startAndWait(_wait, context: _plan('free'));
    transport.again = () => connection.setContext(_plan('gold'), _wait);
    expect(await connection.setContext(_plan('paid'), _wait), Readyness.Ready);
    expect(transport.plans, ['paid', 'gold']);
    expect(repo.getString('tofu'), 'gold');
  });

  test('a listener told of a new connection changes the plan again', () async {
    final first = await stopped(403);
    await first.setContext(_plan('paid'), Duration.zero);
    final second = connect();
    Future<Readyness>? again;
    repo.connectionFailedStream.where((failed) => !failed).listen((_) {
      again ??= second.setContext(_plan('gold'), _wait);
    });
    await second.startAndWait(_wait);
    await again!;
    await Future<void>.delayed(_settle);
    expect(contexts.last, 'plan=gold,userkey=ling');
    expect(repo.getString('tofu'), 'gold');
    expect(repo.readyness, Readyness.Ready);
  });

  // polling_transport.context_changed.same_context
  test(
    'a transport that brings a full set and then throws has answered',
    () async {
      final transport = _FailsFirst(
        changes: 1,
        starts: true,
        bringsChange: true,
      );
      final connection = FeatureHubConnection(
        repository: repo,
        transportFactory: (target) => transport..target = target,
      );
      addTearDown(connection.close);
      await connection.startAndWait(_wait, context: _plan('free'));
      await connection
          .setContext(_plan('paid'), _wait)
          .catchError((_) => Readyness.Ready);
      expect(repo.getString('tofu'), 'paid');
      await connection.setContext(_plan('paid'), _wait);
      await pumpEventQueue();
      expect(transport.told, 1);
    },
  );

  // feature-store.yaml raw_feature_updates.which_are_stores; conformance
  // own-store-is-a-store
  for (final (source, asks) in [('my-cache-store', 1), ('my-cache', 0)]) {
    test('features from $source '
        '${asks == 0 ? 'are' : 'are not'} the source\'s answer', () async {
      repo.notify(SSEResultState.features, [
        _tofu('silken', 0),
      ], source: source);
      expect(repo.sourceAnswered, asks == 0);
      final transport = _FailsFirst(changes: 0);
      final connection = FeatureHubConnection(
        repository: repo,
        transportFactory: (target) => transport..target = target,
      );
      addTearDown(connection.close);
      await connection
          .startAndWait(_settle, context: _plan('free'))
          .catchError((_) => Readyness.Stale);
      transport.told = 0;
      repo.notify(SSEResultState.features, [
        _tofu('silken', 0),
      ], source: source);
      await connection.setContext(_plan('free'), _wait);
      await pumpEventQueue();
      expect(transport.told, asks);
    });
  }

  // polling_transport.context_changed.initialised_again
  for (final stored in [false, true]) {
    test('started again with a client-evaluated key and an interval of 0, it '
        'asks once more until a request has succeeded'
        '${stored ? ', with a store\'s features' : ''}', () async {
      if (stored) {
        repo.notify(SSEResultState.features, [
          _tofu('silken', 0),
        ], source: 'a-store');
      }
      final connection = connect(
        interval: Duration.zero,
        apiKey: 'default/env/key*x',
      );
      statuses = [503, 503];
      for (final requests in [1, 2, 3, 3]) {
        await connection.startAndWait(_wait);
        await Future<void>.delayed(_settle);
        expect(contexts, hasLength(requests));
      }
      expect(repo.readyness, Readyness.Ready);
      expect(repo.getString('tofu'), 'null');
    });
  }

  test(
    'started again with a server-evaluated key and an interval of 0, it asks '
    'once more until a request has succeeded, for any plan',
    () async {
      final connection = connect(interval: Duration.zero);
      statuses = [503, 503];
      await connection.startAndWait(_wait, context: _plan('free'));
      for (final requests in [2, 3, 3]) {
        await connection.start();
        await Future<void>.delayed(_settle);
        expect(contexts, List.filled(requests, 'plan=free,userkey=ling'));
      }
      expect(repo.readyness, Readyness.Ready);
      // (one has succeeded, so only asking for the context itself asks again)
      statuses = [503];
      await connection.setContext(_plan('paid'), _wait);
      expect(contexts, hasLength(4));
      await connection.start();
      await Future<void>.delayed(_settle);
      expect(contexts, hasLength(4));
      await connection.setContext(_plan('paid'), _wait);
      expect(contexts, hasLength(5));
    },
  );

  test(
    'a transport told of a plan, or closed, that changes it: the last one is '
    'asked for',
    () async {
      final told = <String>[];
      late FeatureHubConnection newest;
      FeatureHubConnection make({String? onTold, String? onClose}) {
        late final FeatureHubConnection made;
        return made = newest = FeatureHubConnection(
          host: 'http://kwong.test',
          apiKey: 'default/env/key',
          repository: repo,
          transportFactory: (target) => _Changing(
            target,
            told,
            onTold: () {
              if (onTold != null && told.last == 'paid') {
                made.setContext(_plan(onTold), _wait).ignore();
              }
            },
            onClose: () {
              if (onClose != null) {
                made.setContext(_plan(onClose), _wait).ignore();
              }
            },
          ),
        );
      }

      final first = make(onTold: 'gold', onClose: 'basic');
      await first.startAndWait(_wait, context: _plan('free'));
      await first.setContext(_plan('paid'), _wait);
      expect(told, ['free', 'paid', 'gold']);
      expect(repo.evaluate('tofu').value, 'gold');

      final second = make();
      addTearDown(second.close);
      await second.startAndWait(_wait);
      await pumpEventQueue();
      expect(identical(newest, second), true);
      expect(told.last, 'basic');
      expect(repo.evaluate('tofu').value, 'basic');
      expect(repo.readyness, Readyness.Ready);
    },
  );

  test('an empty set is an answer', () async {
    final transport = _FailsFirst(changes: 0);
    final connection = FeatureHubConnection(
      repository: repo,
      transportFactory: (target) => transport..target = target,
    );
    addTearDown(connection.close);
    await connection
        .startAndWait(_settle, context: _plan('free'))
        .catchError((_) => Readyness.NotReady);
    transport.target
        .receiver(forContext: transport.target.contextHeader)
        .notify(SSEResultState.features, []);
    expect(repo.readyness, Readyness.Ready);
    await connection.setContext(_plan('free'), _wait);
    await pumpEventQueue();
    expect(transport.told, 0);
  });

  test('one that is rejected too is told again', () async {
    await stopped(403);
    listen();
    await pumpEventQueue();
    told.clear();
    statuses = [403];
    final second = connect();
    expect(await second.startAndWait(_wait), Readyness.Stale);
    await pumpEventQueue();
    expect(told, ['failed false', 'failed true']);
    await second.setContext(_plan('paid'), _wait);
    expect(contexts, hasLength(2));
  });

  for (final apiKey in ['default/env/key', 'default/env/key*1']) {
    test('rejected before any features, one in its place starts afresh '
        '($apiKey)', () async {
      statuses = [403];
      listen();
      final first = connect(apiKey: apiKey);
      expect(
        await first.startAndWait(_wait, context: _plan('free')),
        Readyness.Failed,
      );
      await pumpEventQueue();
      final second = connect(apiKey: apiKey);
      expect(repo.readyness, Readyness.NotReady);
      await pumpEventQueue();
      expect(await second.startAndWait(_wait), Readyness.Ready);
      await pumpEventQueue();
      expect(told.whereType<Readyness>(), [
        Readyness.NotReady,
        Readyness.Failed,
        Readyness.NotReady,
        Readyness.Ready,
      ]);
    });
  }

  test('a read asks again once the interval has passed', () async {
    enablePollingTestMode();
    await stopped(403);
    const interval = Duration(milliseconds: 100);
    final second = connect(interval: interval);
    await second.startAndWait(_wait);
    await second.refreshIfStale();
    expect(contexts, hasLength(2));
    await Future<void>.delayed(interval * 1.5);
    await second.refreshIfStale();
    expect(contexts, hasLength(3));
  });

  group('the first listener', () {
    for (final stale in [false, true]) {
      for (final (name, heard) in [
        ('replaces it', 0),
        ('replaces it, and that fails', 1),
        ('closes it', 1),
        ('cannot replace it', 1),
      ]) {
        test(
          'told that the ${stale ? 'environment is stale' : 'connection '
                    'has failed'} $name: the second hears of $heard',
          () async {
            final first = connect();
            await first.startAndWait(_wait, context: _plan('free'));
            void stop() => stale
                ? repo.markEnvironmentStale()
                : repo.notify(SSEResultState.failure, null);
            final stream = stale
                ? repo.environmentStaleStream
                : repo.connectionFailedStream;
            var done = false;
            void act() {
              if (done) return;
              done = true;
              if (name == 'closes it') {
                first.close();
                return;
              }
              if (name == 'cannot replace it') {
                expect(
                  () => FeatureHubConnection(
                    repository: repo,
                    transportFactory: (_) => throw StateError('chago'),
                  ),
                  throwsStateError,
                );
                return;
              }
              FeatureHubConnection(repository: repo, transport: _Idle());
              if (name != 'replaces it') stop();
            }

            stream.where((s) => s).listen((_) => act());
            stream.where((s) => s).listen((_) => told.add('stopped'));
            await pumpEventQueue();
            stop();
            await pumpEventQueue();
            expect(told, List.filled(heard, 'stopped'));
          },
        );
      }
    }

    test('of readiness replaces it: the second is not told Failed', () async {
      connect();
      repo.readynessStream.where((r) => r == Readyness.Failed).listen((_) {
        FeatureHubConnection(repository: repo, transport: _Idle());
      });
      repo.readynessStream.listen(told.add);
      await pumpEventQueue();
      repo.notify(SSEResultState.failure, null);
      await pumpEventQueue();
      expect(told, [Readyness.NotReady]);
    });
  });

  for (final interval in [const Duration(minutes: 1), Duration.zero]) {
    test('flags read without a pause while requests end make no others '
        '(interval $interval)', () async {
      final connection = connect(interval: interval);
      var reading = true;
      Future<void> read() async {
        while (reading) {
          await connection.refreshIfStale();
          await Future<void>.delayed(Duration.zero);
        }
      }

      answer = Future<void>.delayed(_settle);
      final started = connection.startAndWait(_wait, context: _plan('free'));
      final readers = [for (var i = 0; i < 5; i++) read()];
      await started;
      await Future<void>.delayed(_settle);
      expect(contexts, hasLength(1));
      answer = Future<void>.delayed(_settle);
      await connection.setContext(_plan('paid'), _wait);
      await Future<void>.delayed(_settle);
      reading = false;
      await Future.wait(readers);
      expect(contexts, ['plan=free,userkey=ling', 'plan=paid,userkey=ling']);
    });
  }
}

/// An application's own transport, which can be started again once closed.
class _Reused implements FeatureHubTransport {
  late FeatureHubTransportTarget target;
  bool open = false;
  int _version = 0;

  void send(String value) {
    if (!open) return;
    target.receiver(forContext: target.contextHeader).notify(
      SSEResultState.features,
      [
        {
          'id': '1',
          'key': 'tofu',
          'version': ++_version,
          'type': 'STRING',
          'value': value,
        },
      ],
    );
  }

  @override
  Future<void> start() async {
    open = true;
    send('plain');
  }

  @override
  Future<void> contextChanged() async =>
      send(target.contextAttributes['plan']!.single);

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async => open = false;
}

/// An application's own transport, which fails to start, and then for the first
/// [changes] of the context.
class _FailsFirst extends _Reused {
  int changes;

  /// Whether it starts, after all.
  final bool starts;

  /// Whether it brings features before it fails to start.
  final bool brings;

  /// Whether it brings a changed context's features before it throws.
  final bool bringsChange;
  int told = 0;

  _FailsFirst({
    required this.changes,
    this.starts = false,
    this.brings = false,
    this.bringsChange = false,
  });

  @override
  Future<void> start() async {
    if (starts) return super.start();
    open = true;
    if (brings) send('plain');
    throw StateError('chago');
  }

  @override
  Future<void> contextChanged() async {
    told++;
    if (bringsChange) await super.contextChanged();
    if (changes-- > 0) throw StateError('chago');
    return super.contextChanged();
  }
}

/// An application's own transport, which takes the context as it is made.
class _Eager extends _Idle {
  static int _version = 0;
  final FeatureHubTransportTarget target;
  late FeatureHubReceiver receiver = take();

  _Eager(this.target) {
    receiver;
  }

  FeatureHubReceiver take() =>
      target.receiver(forContext: target.contextHeader);

  @override
  Future<void> start() async => receiver.notify(SSEResultState.features, [
    {
      'id': '1',
      'key': 'tofu',
      'version': ++_version,
      'type': 'STRING',
      'value': receiver.contextHeader!.split(',').first.split('=').last,
    },
  ]);
}

class _Idle implements FeatureHubTransport {
  @override
  Future<void> start() async {}

  @override
  Future<void> contextChanged() async {}

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}

/// An application's own transport, which changes the plan as it is told of a
/// change.
class _ChangesAgain extends _Reused {
  Future<void> Function()? again;
  final plans = <String>[];

  @override
  Future<void> contextChanged() async {
    final plan = target.contextAttributes['plan']!.single;
    plans.add(plan);
    if (plan == 'paid') {
      again!().ignore();
      throw StateError('chago');
    }
    // (the older change's error comes first)
    await Future<void>.delayed(_settle);
    return super.contextChanged();
  }
}

/// An application's own transport, which may change the user's plan when it is
/// told of one, or closed.
class _Changing extends _Idle {
  final FeatureHubTransportTarget target;
  final List<String> told;
  final void Function() onTold;
  final void Function() onClose;
  var _closed = false;

  _Changing(
    this.target,
    this.told, {
    required this.onTold,
    required this.onClose,
  });

  @override
  Future<void> start() => contextChanged();

  @override
  Future<void> contextChanged() async {
    final plan = target.contextAttributes['plan']!.single;
    final receiver = target.receiver(forContext: target.contextHeader);
    told.add(plan);
    onTold();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    receiver.notify(SSEResultState.features, [
      {'id': '1', 'key': 'tofu', 'version': 1, 'type': 'STRING', 'value': plan},
    ]);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    onClose();
  }
}
