// A context change's requests (featurehub-protocol.yaml 1.6.0
// polling_transport.context_changed, feature-snapshot-protocol.yaml 2.2.0
// client-etag-context-change).
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart';
import 'package:featurehub_sse_client/featurehub_sse_client.dart'
    show ReconnectPolicy;
import 'package:test/test.dart';

const _wait = Duration(seconds: 2);
MappedContext _context(String shop) => mapEvaluationContext({'shop': shop});

void main() {
  late HttpServer server;
  late List<({String user, String? ifNoneMatch})> requests;

  /// The users whose requests fail.
  late Set<String> failing;
  Completer<void>? held;

  setUp(() async {
    requests = [];
    failing = {};
    held = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final header = request.headers.value('x-featurehub');
      final user =
          header?.split('=').last ?? request.uri.queryParameters['shop']!;
      final ifNoneMatch = request.headers.value('if-none-match');
      requests.add((user: user, ifNoneMatch: ifNoneMatch));
      await held?.future;
      final response = request.response;
      if (failing.contains(user)) {
        response.statusCode = 503;
      } else if (ifNoneMatch == '"$user"') {
        response.statusCode = 304;
      } else {
        final features = [
          {
            'id': 'w',
            'key': 'who',
            'version': 1,
            'type': 'STRING',
            'value': user,
          },
        ];
        response.headers
          ..contentType = ContentType.json
          ..set('etag', '"$user"');
        response.write(
          jsonEncode(
            header == null
                ? {'features': features}
                : [
                    {'id': 'env', 'features': features},
                  ],
          ),
        );
      }
      await response.close();
    });
  });
  tearDown(() => server.close(force: true));

  for (final own in [true, false]) {
    group(own ? 'your own server' : 'FeatureHub', () {
      late FeatureHubConnection connection;

      Future<void> start([Duration interval = Duration.zero]) {
        final url = 'http://127.0.0.1:${server.port}';
        connection = own
            ? FeatureHubConnection(
                featuresUrl: '$url/features',
                mode: FeatureHubUpdateMode.passivePolling,
                pollInterval: interval,
              )
            : FeatureHubConnection(
                host: url,
                apiKey: 'env/key',
                mode: FeatureHubUpdateMode.passivePolling,
                pollInterval: interval,
              );
        return connection.start(context: _context('pastry'));
      }

      tearDown(() => connection.close());

      test('going back to the last context fetched loads its features '
          'again', () async {
        await start();
        failing = {'chicken'};
        await connection.setContext(
          _context('chicken'),
          const Duration(milliseconds: 100),
        );
        expect(connection.contextChangePending, true);
        expect(
          await connection.setContext(_context('pastry'), _wait),
          Readyness.Ready,
        );
        expect(connection.repository.getString('who'), 'pastry');
        expect(requests.last, (user: 'pastry', ifNoneMatch: null));
      });

      test('going back before the other context was fetched', () async {
        await start();
        held = Completer();
        // a refresh in flight, so the changes' requests wait for it
        final away = connection.setContext(_context('chicken'), _wait);
        final back = connection.setContext(_context('pastry'), _wait);
        held!.complete();
        held = null;
        await Future.wait([away, back]);
        expect(connection.repository.readyness, Readyness.Ready);
        expect(connection.repository.getString('who'), 'pastry');
      });

      test('asking for a context again after its request failed makes '
          'another; nothing else does', () async {
        await start();
        failing = {'chicken'};
        await connection.setContext(
          _context('chicken'),
          const Duration(milliseconds: 100),
        );
        expect(requests, hasLength(2));
        await connection.refreshIfStale();
        expect(requests, hasLength(2));
        // a resolution only waits
        await connection.setContext(
          _context('chicken'),
          const Duration(milliseconds: 100),
          askAgain: false,
        );
        expect(requests, hasLength(2));

        failing = {};
        expect(
          await connection.setContext(_context('chicken'), _wait),
          Readyness.Ready,
        );
        expect(requests, hasLength(3));
        expect(connection.repository.getString('who'), 'chicken');
        // its features have arrived: nothing to ask for
        await connection.setContext(_context('chicken'), _wait);
        expect(requests, hasLength(3));
      });

      test('with passive polling, a read asks again for a context whose '
          'request failed, once an interval', () async {
        minPollingInterval = const Duration(milliseconds: 1);
        addTearDown(() => minPollingInterval = defaultMinPollingInterval);
        await start(const Duration(milliseconds: 200));
        failing = {'chicken'};
        await connection.setContext(
          _context('chicken'),
          const Duration(milliseconds: 50),
        );
        failing = {};
        await connection.refreshIfStale();
        expect(requests, hasLength(2));
        await Future<void>.delayed(const Duration(milliseconds: 220));
        await connection.refreshIfStale();
        expect(requests, hasLength(3));
        expect(connection.repository.readyness, Readyness.Ready);
        expect(connection.repository.getString('who'), 'chicken');
      });

      test('asking for it while its request is in flight waits for '
          'that one', () async {
        await start();
        held = Completer();
        final first = connection.setContext(_context('chicken'), _wait);
        var answered = false;
        final second = connection
            .setContext(_context('chicken'), _wait)
            .whenComplete(() => answered = true);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(answered, false);
        held!.complete();
        expect(await Future.wait([first, second]), [
          Readyness.Ready,
          Readyness.Ready,
        ]);
        expect(requests, hasLength(2));
      });
    });
  }

  for (final mode in FeatureHubUpdateMode.values) {
    test('once closed, nothing asks (${mode.name})', () async {
      minPollingInterval = const Duration(milliseconds: 1);
      addTearDown(() => minPollingInterval = defaultMinPollingInterval);
      failing = {'pastry'};
      final connection = FeatureHubConnection(
        host: 'http://127.0.0.1:${server.port}',
        apiKey: 'env/key',
        mode: mode,
        pollInterval: const Duration(milliseconds: 150),
        // the attempt that fails is waiting to be made again
        reconnectPolicy: const ReconnectPolicy(
          delay: Duration(milliseconds: 150),
        ),
      );
      unawaited(connection.start(context: _context('pastry')));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(requests, hasLength(1));
      await connection.close();
      connection.repository.clientContext.attr('shop', 'chicken').build();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await connection.refreshIfStale();
      await connection.start(context: _context('chicken'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(requests, hasLength(1));
    });
  }

  test("a context changed as soon as the last one's features arrive does not "
      'take them for its own', () async {
    final connection = FeatureHubConnection(
      transportFactory: (target) => _Silent(),
    );
    addTearDown(connection.close);
    final repository = connection.repository;
    await connection.start(context: _context('kwong'));
    repository.notify(SSEResultState.features, const <Object>[]);
    await pumpEventQueue();
    final pastry = connection.setContext(_context('pastry'), _wait);
    // pastry's features, and the change, before any event is delivered
    repository.notify(SSEResultState.features, const <Object>[]);
    final chicken = connection.setContext(_context('chicken'), _wait);
    repository.notify(SSEResultState.failure, null);
    await Future.wait([pastry, chicken]);
    await pumpEventQueue();
    expect(connection.contextUnavailable, true);
    await connection.setContext(_context('pastry'), _wait);
    expect(connection.contextUnavailable, false);
  });

  // conformance: direct-context-change
  group('a context changed on the connection itself', () {
    late FeatureHubConnection connection;
    late ClientFeatureRepository repository;
    setUp(() async {
      connection = FeatureHubConnection(
        transportFactory: (target) => _Silent(),
      );
      repository = connection.repository;
      addTearDown(connection.close);
      await connection.start(context: _context('pastry'));
    });

    void features() =>
        repository.notify(SSEResultState.features, const <Object>[]);

    Future<bool> finished(Future<Object?> f) async {
      var done = false;
      f.whenComplete(() => done = true).ignore();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return done;
    }

    test('is waited for until its features arrive', () async {
      features();
      final changed = connection.setContext(_context('chicken'), _wait);
      expect(await finished(changed), false);
      expect(repository.readyness, Readyness.Stale);
      features();
      expect(await changed, Readyness.Ready);
    });

    test('is waited for again before any features have arrived', () async {
      final first = connection.setContext(_context('chicken'), _wait);
      final again = connection.setContext(_context('chicken'), _wait);
      expect(await finished(again), false);
      features();
      expect(await Future.wait([first, again]), [
        Readyness.Ready,
        Readyness.Ready,
      ]);
    });

    test('is waited for no longer once closed', () async {
      features();
      final changed = connection.setContext(
        _context('chicken'),
        const Duration(seconds: 20),
      );
      expect(await finished(changed), false);
      await connection.close();
      expect(await finished(changed), true);
      expect(await changed, Readyness.Stale);
    });
  });

  test('a transport of your own is asked again if its contextChanged '
      'failed', () async {
    late _FailingOnce transport;
    final connection = FeatureHubConnection(
      transportFactory: (target) => transport = _FailingOnce(target.repository),
    );
    await connection.start(context: _context('pastry'));
    await expectLater(
      connection.setContext(_context('chicken'), _wait),
      throwsStateError,
    );
    expect(
      await connection.setContext(_context('chicken'), _wait),
      Readyness.Ready,
    );
    expect(transport.asked, 2);
  });
}

class _FailingOnce implements FeatureHubTransport {
  final ClientFeatureRepository repository;
  int asked = 0;

  _FailingOnce(this.repository);

  @override
  Future<void> start() async =>
      repository.notify(SSEResultState.features, const <Object>[]);

  @override
  Future<void> contextChanged() async {
    if (++asked == 1) throw StateError('no route to kwong');
    repository.notify(SSEResultState.features, const <Object>[]);
  }

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}

class _Silent implements FeatureHubTransport {
  @override
  Future<void> start() async {}

  @override
  Future<void> contextChanged() async {}

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}
