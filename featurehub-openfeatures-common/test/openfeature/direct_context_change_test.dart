// The SDK used without a provider, with a server-evaluated key: how long the
// call that changes the context waits, and for which context
// (featurehub-protocol.yaml 1.9.0 single_context.used_directly).
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart' show SSEResultState;
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart';
import 'package:test/test.dart';

const _wait = Duration(seconds: 5);
const _soon = Duration(milliseconds: 80);

MappedContext _context(String user) =>
    mapEvaluationContext({'targetingKey': user});

void main() {
  late HttpServer server;
  late List<String> requests;

  /// The status each user's requests are answered with, once it is known.
  late Map<String, Completer<int>> answers;

  void answer(String user, [int status = 200]) =>
      answers.putIfAbsent(user, Completer.new).complete(status);

  setUp(() async {
    minPollingInterval = const Duration(milliseconds: 1);
    requests = [];
    answers = {};
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final user = request.headers.value('x-featurehub')!.split('=').last;
      requests.add(user);
      final status = await answers.putIfAbsent(user, Completer.new).future;
      final features = [
        {
          'id': 'w',
          'key': 'who',
          'version': 1,
          'type': 'STRING',
          'value': user,
        },
      ];
      final response = request.response..statusCode = status;
      try {
        if (request.uri.queryParameters.containsKey('apiKey')) {
          response.headers.contentType = ContentType.json;
          if (status == 200) {
            response.write(
              jsonEncode([
                {'id': 'env', 'features': features},
              ]),
            );
          }
          await response.close();
        } else {
          response.headers.set('content-type', 'text/event-stream');
          response.bufferOutput = false;
          response.write('event: features\ndata: ${jsonEncode(features)}\n\n');
        }
      } catch (_) {
        // the client has gone
      }
    });
  });
  tearDown(() async {
    minPollingInterval = defaultMinPollingInterval;
    await server.close(force: true);
  });

  ({bool Function() done, Future<void> ended}) watch(Future<Object?> call) {
    var done = false;
    final ended = call.then<void>(
      (_) => done = true,
      onError: (_) => done = true,
    );
    return (done: () => done, ended: ended);
  }

  Future<void> settle() => Future<void>.delayed(_soon);

  group('FeatureHubConnection.setContext', () {
    Future<FeatureHubConnection> connect(
      FeatureHubUpdateMode mode, [
      Duration interval = const Duration(minutes: 1),
    ]) async {
      final connection = FeatureHubConnection(
        host: 'http://127.0.0.1:${server.port}',
        apiKey: 'env/key',
        mode: mode,
        pollInterval: interval,
      );
      addTearDown(connection.close);
      answer('kwong');
      await connection.startAndWait(_wait, context: _context('kwong'));
      expect(connection.repository.getString('who'), 'kwong');
      return connection;
    }

    // conformance: direct-context-change-limit
    test('finishes by its limit while FeatureHub answers 503, and the next '
        'poll that succeeds is used', () async {
      final connection = await connect(
        FeatureHubUpdateMode.activePolling,
        const Duration(milliseconds: 100),
      );
      answer('ling', 503);
      expect(
        await connection
            .setContext(_context('ling'), const Duration(milliseconds: 250))
            .timeout(_wait),
        Readyness.Stale,
      );
      expect(requests.where((r) => r == 'ling').length, greaterThan(1));

      answers.remove('ling');
      answer('ling');
      await connection.repository.readynessStream
          .firstWhere((r) => r == Readyness.Ready)
          .timeout(_wait);
      expect(connection.repository.getString('who'), 'ling');
    });

    test('finishes at once when closed while FeatureHub answers 503', () async {
      final connection = await connect(FeatureHubUpdateMode.activePolling);
      answer('ling', 503);
      final change = watch(
        connection.setContext(_context('ling'), const Duration(minutes: 1)),
      );
      await settle();
      expect(change.done(), false);
      await connection.close();
      await settle();
      expect(change.done(), true);
    });

    // conformance: direct-context-change-overtaken
    for (final mode in FeatureHubUpdateMode.values) {
      for (final failed in [false, true]) {
        test('waits for the newest context when overtaken (${mode.name}'
            '${failed ? ', its own request having failed' : ''})', () async {
          final connection = await connect(mode);
          if (failed) answer('ling', 503);
          final ling = watch(connection.setContext(_context('ling'), _wait));
          await settle();
          expect(requests.last, 'ling');
          expect(ling.done(), false);

          final orm = watch(connection.setContext(_context('orm'), _wait));
          if (!failed) answer('ling');
          await settle();
          expect([ling.done(), orm.done()], [false, false]);

          answer('orm');
          await Future.wait([ling.ended, orm.ended]).timeout(_wait);
          expect(connection.repository.readyness, Readyness.Ready);
          expect(connection.repository.getString('who'), 'orm');
        });
      }
    }

    test("an overtaken change does not fail with its own request's error "
        '(a transport of your own)', () async {
      final transport = _Held();
      final connection = FeatureHubConnection(
        transportFactory: (target) => transport,
      );
      addTearDown(connection.close);
      final repository = connection.repository;
      await connection.start(context: _context('kwong'));
      repository.notify(SSEResultState.features, const <Object>[]);

      final ling = connection.setContext(_context('ling'), _wait);
      final orm = connection.setContext(_context('orm'), _wait);
      final overtaken = watch(ling);
      transport.changes.first.completeError(StateError('no pastry left'));
      await settle();
      expect(overtaken.done(), false);
      repository.notify(SSEResultState.features, const <Object>[]);
      transport.changes.last.complete();
      expect(await Future.wait([ling, orm]), [
        Readyness.Ready,
        Readyness.Ready,
      ]);
    });
  });

  group('FeatureHubRestClient.request', () {
    late ClientFeatureRepository repository;
    late FeatureHubRestClient client;
    setUp(() async {
      final normal = directRequestLimit;
      addTearDown(() => directRequestLimit = normal);
      repository = ClientFeatureRepository();
      client = FeatureHubRestClient('http://127.0.0.1:${server.port}', [
        'env/key',
      ], repository);
      repository.clientContext.userKey('kwong').build();
      answer('kwong');
      await client.request();
    });

    Future<Object?> change(String user) {
      repository.clientContext.userKey(user).build();
      return client.request(force: true);
    }

    test('finishes by its limit when FeatureHub never answers, and features '
        'that come later are used', () async {
      directRequestLimit = const Duration(milliseconds: 100);
      await expectLater(
        change('ling').timeout(_wait),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.duration,
            'duration',
            directRequestLimit,
          ),
        ),
      );
      expect(repository.getString('who'), 'kwong');
      answer('ling');
      await settle();
      expect(repository.getString('who'), 'ling');
    });

    for (final failed in [false, true]) {
      test('waits for the newest context when overtaken'
          '${failed ? ', its own request failing' : ''}', () async {
        final ling = change('ling');
        final first = watch(ling);
        await settle();
        final orm = change('orm');
        final second = watch(orm);
        await settle();
        answer('ling', failed ? 503 : 200);
        await settle();
        expect([first.done(), second.done()], [false, false]);
        answer('orm');
        await Future.wait([ling, orm]).timeout(_wait);
        expect(repository.getString('who'), 'orm');
        expect(requests, ['kwong', 'ling', 'orm']);
      });
    }

    test(
      'makes no other request when the newest features came first',
      () async {
        final ling = change('ling');
        await settle();
        answer('orm');
        await change('orm');
        answer('ling');
        await ling.timeout(_wait);
        expect(repository.getString('who'), 'orm');
        expect(requests, ['kwong', 'ling', 'orm']);
      },
    );

    test('asks for the newest context itself if nothing else has', () async {
      final ling = change('ling');
      await settle();
      repository.clientContext.userKey('orm').build();
      answer('ling');
      answer('orm');
      await ling.timeout(_wait);
      expect(repository.getString('who'), 'orm');
    });

    test('readiness is Stale until the features arrive', () async {
      expect(repository.readyness, Readyness.Ready);
      final ling = change('ling');
      expect(repository.readyness, Readyness.Stale);
      expect(repository.getString('who'), 'kwong');
      answer('ling');
      await ling;
      expect(repository.readyness, Readyness.Ready);

      answer('orm', 503);
      await expectLater(change('orm'), throwsA(anything));
      expect(repository.readyness, Readyness.Stale);
      // the same context's refresh is not a change
      await change('ling');
      expect(repository.readyness, Readyness.Ready);
      final refresh = change('ling');
      expect(repository.readyness, Readyness.Ready);
      await refresh;
    });

    test('still throws when the request of the newest context fails', () async {
      answer('ling', 503);
      await expectLater(change('ling'), throwsA(anything));
      expect(repository.getString('who'), 'kwong');
    });
  });
}

class _Held implements FeatureHubTransport {
  final List<Completer<void>> changes = [];

  @override
  Future<void> start() async {}

  @override
  Future<void> contextChanged() {
    changes.add(Completer());
    return changes.last.future;
  }

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}
