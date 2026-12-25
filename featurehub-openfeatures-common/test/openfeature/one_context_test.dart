// Everything a request says, and brings, is one context's
// (featurehub-protocol.yaml 1.13.0 providers.context_change.requests,
// transport.context_of_features, featurehub_edge.extra_headers.client_defaults;
// conformance context-and-sha-match, superseded-rejection,
// transport-late-features, client-default-headers).
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show BaseOptions, Dio;
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

const _wait = Duration(seconds: 5);
MappedContext _context(String shop) => mapEvaluationContext({'shop': shop});

Object _who(String? user) => [
  {'id': 'w', 'key': 'who', 'version': 1, 'type': 'STRING', 'value': user},
];

void main() {
  late HttpServer server;
  late List<HttpRequest> requests;

  /// Answers a user's request before (or instead of) the features.
  late Map<String, Future<bool> Function(HttpRequest request)> special;

  String? userOf(HttpRequest r) =>
      r.headers.value('x-featurehub')?.split('=').last ??
      r.uri.queryParameters['shop'];

  setUp(() async {
    requests = [];
    special = {};
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request);
      final user = userOf(request);
      final response = request.response;
      try {
        if (await special[user]?.call(request) ?? false) return;
        if (request.uri.path == '/own') {
          response.headers
            ..contentType = ContentType.json
            ..set('etag', '"$user"');
          response.write(jsonEncode({'features': _who(user)}));
        } else if (request.uri.path == '/features') {
          response.headers.contentType = ContentType.json;
          response.write(
            jsonEncode([
              {'id': 'env', 'features': _who(user)},
            ]),
          );
        } else {
          response.headers.contentType = ContentType('text', 'event-stream');
          response.bufferOutput = false;
          response.write(
            'event: features\nid: $user\ndata: ${jsonEncode(_who(user))}\n\n',
          );
          await response.flush();
          return;
        }
        await response.close();
      } on Exception {
        // the client has gone
      }
    });
  });
  tearDown(() => server.close(force: true));

  FeatureHubConnection connect(
    FeatureHubUpdateMode mode, {
    bool own = false,
    Dio? dio,
  }) {
    final url = 'http://127.0.0.1:${server.port}';
    final connection = FeatureHubConnection(
      host: own ? null : url,
      apiKey: own ? null : 'env/key',
      featuresUrl: own ? '$url/own' : null,
      mode: mode,
      pollInterval: Duration.zero,
      dio: dio,
    );
    addTearDown(connection.close);
    return connection;
  }

  const modes = [
    FeatureHubUpdateMode.streaming,
    FeatureHubUpdateMode.passivePolling,
  ];

  for (final mode in modes) {
    test('every request\'s contextSha is of its own context, however quick '
        'the changes ($mode)', () async {
      final connection = connect(mode);
      await connection.startAndWait(_wait, context: _context('tofu'));
      for (var ms = 0; ms <= 30; ms += 3) {
        final first = connection.setContext(_context('pastry$ms'), _wait);
        if (ms > 0) await Future<void>.delayed(Duration(milliseconds: ms));
        await connection.setContext(_context('chicken$ms'), _wait);
        await first;
        expect(connection.repository.getString('who'), 'chicken$ms');
      }
      expect(requests.length, greaterThan(12));
      for (final r in requests) {
        expect(
          r.uri.queryParameters['contextSha'],
          '${sha256.convert(utf8.encode(r.headers.value('x-featurehub')!))}',
        );
      }
    });
  }

  for (final own in [false, true]) {
    for (final mode in own ? [FeatureHubUpdateMode.passivePolling] : modes) {
      final name = '${own ? 'your own server' : 'FeatureHub'}, $mode';

      for (final status in [403, 236]) {
        test('$status for an earlier context is not the end ($name)', () async {
          final connection = connect(mode, own: own);
          await connection.startAndWait(_wait, context: _context('tofu'));
          final asked = Completer<void>();
          final answer = Completer<void>();
          special['pastry'] = (request) async {
            asked.complete();
            await answer.future;
            request.response.statusCode = status;
            if (status == 236) request.response.write('[{"id": "env"}]');
            await request.response.close();
            return true;
          };
          final pastry = connection.setContext(_context('pastry'), _wait);
          await asked.future;
          final ormAsked = Completer<void>();
          final ormAnswer = Completer<void>();
          special['chicken'] = (_) async {
            ormAsked.complete();
            await ormAnswer.future;
            return false;
          };
          final chicken = connection.setContext(_context('chicken'), _wait);
          answer.complete();
          // it is handled while the change is still in progress
          await ormAsked.future;
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(connection.contextChangePending, true);
          expect(connection.connectionFailed, false);
          expect(connection.environmentStale, false);
          ormAnswer.complete();
          expect(await Future.wait([pastry, chicken]), [
            Readyness.Ready,
            Readyness.Ready,
          ]);
          expect(connection.connectionFailed, false);
          expect(connection.environmentStale, false);
          expect(connection.repository.getString('who'), 'chicken');
          expect(requests.map(userOf), ['tofu', 'pastry', 'chicken']);

          // the new one's own rejection is
          special['juad'] = (request) async {
            request.response.statusCode = 403;
            await request.response.close();
            return true;
          };
          await connection.setContext(_context('juad'), _wait);
          expect(connection.connectionFailed, true);
        });
      }
    }
  }

  // each change counts on its own: the header is the same as at the first, but
  // that request was for an earlier context
  for (final own in [false, true]) {
    for (final mode in own ? [FeatureHubUpdateMode.passivePolling] : modes) {
      test('changed back to a context, its first request\'s answer is not used '
          '(${own ? 'your own server' : 'FeatureHub'}, $mode)', () async {
        final connection = connect(mode, own: own);
        await connection.startAndWait(_wait, context: _context('tofu'));
        final asked = Completer<void>();
        final answer = Completer<void>();
        special['pastry'] = (request) async {
          if (asked.isCompleted) return false;
          asked.complete();
          await answer.future;
          request.response.statusCode = 403;
          await request.response.close();
          return true;
        };
        final changes = [connection.setContext(_context('pastry'), _wait)];
        await asked.future;
        changes
          ..add(connection.setContext(_context('chicken'), _wait))
          ..add(connection.setContext(_context('pastry'), _wait));
        answer.complete();
        await Future.wait(changes);
        expect(connection.connectionFailed, false);
        expect(connection.repository.readyness, Readyness.Ready);
        expect(connection.repository.getString('who'), 'pastry');
        expect(requests.where((r) => userOf(r) == 'pastry').length, 2);
      });
    }
  }

  test('a request made directly, changed back to its context meanwhile, waits '
      'for another', () async {
    final repo = ClientFeatureRepository()
      ..clientContext.attr('shop', 'pastry');
    final client = FeatureHubRestClient('http://127.0.0.1:${server.port}', [
      'env/key',
    ], repo);
    final answer = Completer<void>();
    final asked = Completer<void>();
    special['pastry'] = (request) async {
      if (asked.isCompleted) return false;
      asked.complete();
      await answer.future;
      return false;
    };
    final request = client.request();
    await asked.future;
    repo.clientContext.attr('shop', 'chicken').build();
    repo.clientContext.attr('shop', 'pastry').build();
    answer.complete();
    await request;
    expect(requests.map(userOf), ['pastry', 'pastry']);
    expect(repo.getString('who'), 'pastry');
  });

  test(
    'edge.stale for an earlier context is not a stale environment',
    () async {
      final connection = connect(FeatureHubUpdateMode.streaming);
      await connection.startAndWait(_wait, context: _context('tofu'));
      final asked = Completer<void>();
      final answer = Completer<void>();
      special['pastry'] = (request) async {
        final response = request.response;
        response.headers.contentType = ContentType('text', 'event-stream');
        response.bufferOutput = false;
        response.write(': open\n\n');
        await response.flush();
        asked.complete();
        await answer.future;
        response.write('event: config\ndata: {"edge.stale": true}\n\n');
        await response.flush();
        return true;
      };
      final pastry = connection.setContext(_context('pastry'), _wait);
      await asked.future;
      final chicken = connection.setContext(_context('chicken'), _wait);
      answer.complete();
      await Future.wait([pastry, chicken]);
      expect(connection.environmentStale, false);
      expect(connection.repository.getString('who'), 'chicken');
    },
  );

  test('a request made directly: a rejection for an earlier context is not '
      'the end', () async {
    final repo = ClientFeatureRepository()..clientContext.attr('shop', 'tofu');
    final client = FeatureHubRestClient('http://127.0.0.1:${server.port}', [
      'env/key',
    ], repo);
    await client.request();
    final answer = Completer<void>();
    final asked = Completer<void>();
    special['pastry'] = (request) async {
      asked.complete();
      await answer.future;
      request.response.statusCode = 403;
      await request.response.close();
      return true;
    };
    repo.clientContext.attr('shop', 'pastry').build();
    final request = client.request(force: true);
    await asked.future;
    repo.clientContext.attr('shop', 'chicken').build();
    answer.complete();
    await request;
    expect(client.isConnectionDead, false);
    expect(repo.connectionFailed, false);
    expect(repo.getString('who'), 'chicken');
  });

  group('a transport of your own', () {
    late FeatureHubTransportTarget target;
    late FeatureHubConnection connection;

    Future<void> start({bool sendContext = true}) async {
      connection = FeatureHubConnection(
        sendContext: sendContext,
        transportFactory: (t) {
          target = t;
          return _Quiet();
        },
      );
      addTearDown(connection.close);
      await connection.start(context: _context('pastry'));
    }

    test('names the context its features are for, and late ones are '
        'ignored', () async {
      await start();
      final pastry = target.receiver(forContext: target.contextHeader);
      pastry.notify(SSEResultState.features, _who('pastry'));
      expect(connection.repository.getString('who'), 'pastry');

      final change = connection.setContext(_context('chicken'), _wait);
      final chicken = target.receiver(forContext: target.contextHeader);
      expect([pastry.isCurrent, chicken.isCurrent], [false, true]);
      pastry
        ..notify(SSEResultState.features, _who('late'))
        ..notify(SSEResultState.feature, {
          'id': 'w',
          'key': 'who',
          'version': 9,
          'type': 'STRING',
          'value': 'late',
        })
        ..notify(SSEResultState.deleteFeature, {'id': 'w', 'key': 'who'})
        ..notify(SSEResultState.failure, null)
        ..markEnvironmentStale();
      expect(connection.contextChangePending, true);
      expect(connection.repository.getString('who'), 'pastry');
      expect(connection.connectionFailed, false);
      expect(connection.environmentStale, false);

      chicken.notify(SSEResultState.features, _who('chicken'));
      expect(await change, Readyness.Ready);
      expect(connection.repository.getString('who'), 'chicken');
      chicken.notify(SSEResultState.failure, null);
      expect(connection.connectionFailed, true);
      // the features held are still chicken's
      expect(connection.contextUnavailable, false);
    });

    test('is for an earlier context once it has changed, also when it has '
        'changed back', () async {
      await start();
      final first = target.receiver(forContext: target.contextHeader);
      unawaited(connection.setContext(_context('chicken'), _wait));
      unawaited(connection.setContext(_context('pastry'), _wait));
      final now = target.receiver(forContext: target.contextHeader);
      expect(first.contextHeader, now.contextHeader);
      expect([first.isCurrent, now.isCurrent], [false, true]);
      // building the same context again is no change
      connection.repository.clientContext.build();
      expect(now.isCurrent, true);
      now.notify(SSEResultState.features, _who('pastry'));
    });

    test('may still notify the repository directly, and with no context sent '
        'its features are always current', () async {
      await start(sendContext: false);
      final receiver = target.receiver(forContext: null);
      connection.repository.clientContext.attr('shop', 'chicken').build();
      receiver.notify(SSEResultState.features, _who('anyone'));
      expect(connection.repository.getString('who'), 'anyone');
      target.repository.notify(SSEResultState.features, _who('direct'));
      expect(connection.repository.getString('who'), 'direct');
    });
  });

  group('the protocol headers among the application\'s Dio\'s defaults are '
      'not sent,', () {
    Dio dio() => Dio(
      BaseOptions(
        headers: {
          'X-FeatureHub': 'shop=wrong',
          'if-none-match': '"wrong"',
          'Last-Event-ID': 'wrong',
          'x-shop': 'kwong-pastry',
        },
      ),
    );
    void check(HttpRequest r, {String? context, String? etag}) {
      expect(r.headers.value('x-featurehub'), context);
      expect(r.headers.value('if-none-match'), etag);
      expect(r.headers.value('last-event-id'), null);
      expect(r.headers.value('x-shop'), 'kwong-pastry');
    }

    test('polling FeatureHub', () async {
      final connection = connect(
        FeatureHubUpdateMode.passivePolling,
        dio: dio(),
      );
      await connection.start(context: mapEvaluationContext({}));
      check(requests.single);
      await connection.setContext(_context('chicken'), _wait);
      check(requests.last, context: 'shop=chicken');
    });

    test('polling your own server, or updating a feature', () async {
      final own = dio();
      final client = FeatureSnapshotClient(
        'http://127.0.0.1:${server.port}/own',
        ClientFeatureRepository(),
        dio: own,
      );
      await client.request();
      check(requests.last);
      await client.request(force: true);
      check(requests.last, etag: '"null"');

      final updater = FeatureHubFeatureUpdater(
        host: 'http://127.0.0.1:${server.port}',
        apiKey: 'env/key',
        requestTimeout: const Duration(milliseconds: 200),
        dio: own,
      );
      await updater.update('who', const FeatureUpdate.value('chicken'));
      check(requests.last);
      // the application's own Dio is as it was
      expect(own.options.headers, contains('X-FeatureHub'));
    });
  });
}

class _Quiet implements FeatureHubTransport {
  @override
  Future<void> start() async {}
  @override
  Future<void> contextChanged() async {}
  @override
  Future<void> refreshIfStale() async {}
  @override
  Future<void> close() async {}
}
