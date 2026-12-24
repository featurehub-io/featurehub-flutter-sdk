// featurehub-protocol.yaml 1.7.0 transport.one_connection.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart';
import 'package:featurehub_sse_client/featurehub_sse_client.dart'
    show ReconnectPolicy;
import 'package:test/test.dart';

MappedContext _context(String shop) => mapEvaluationContext({'shop': shop});

void main() {
  late ServerSocket server;
  late List<Socket> open;
  late List<String> requests;

  /// What is sent for each request, once [release] completes.
  late String response;
  late Completer<void> release;

  setUp(() async {
    open = [];
    requests = [];
    release = Completer();
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      open.add(socket);
      socket.done.ignore();
      socket.listen(
        (data) async {
          requests.add(String.fromCharCodes(data));
          await release.future;
          if (open.contains(socket)) socket.write(response);
        },
        onError: (_) => open.remove(socket),
        onDone: () {
          open.remove(socket);
          socket.destroy();
        },
      );
    });
  });
  tearDown(() async {
    for (final socket in [...open]) {
      socket.destroy();
    }
    await server.close();
  });

  FeatureHubConnection connect(FeatureHubUpdateMode mode, Duration interval) {
    final connection = FeatureHubConnection(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'env/key',
      mode: mode,
      pollInterval: interval,
    );
    addTearDown(connection.close);
    return connection;
  }

  for (final answers in [true, false]) {
    test('a stream closed before its response headers is not left open '
        '(${answers ? 'they come later' : 'they never come'})', () async {
      response =
          'HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n'
          'event: ack\ndata: {}\n\n';
      final connection = connect(FeatureHubUpdateMode.streaming, Duration.zero);
      await connection.start(context: _context('pastry'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(requests, hasLength(1));
      await connection.close();
      if (answers) release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(open, isEmpty);
      expect(requests, hasLength(1));
    });
  }

  test('a stream whose request times out is not left open', () async {
    response = '';
    final connection = FeatureHubConnection(
      host: 'http://127.0.0.1:${server.port}',
      apiKey: 'env/key',
      mode: FeatureHubUpdateMode.streaming,
      requestTimeout: const Duration(milliseconds: 100),
      reconnectPolicy: const ReconnectPolicy(delay: Duration(seconds: 30)),
    );
    addTearDown(connection.close);
    await connection.start(context: _context('pastry'));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(requests, hasLength(1));
    expect(open, isEmpty);
  });

  for (final mode in [
    FeatureHubUpdateMode.activePolling,
    FeatureHubUpdateMode.passivePolling,
  ]) {
    group(mode.name, () {
      const body =
          '[{"id":"env","features":[{"id":"w","key":"who","version":1,'
          '"type":"STRING","value":"chicken"}]}]';
      setUp(() {
        minPollingInterval = const Duration(milliseconds: 1);
        addTearDown(() => minPollingInterval = defaultMinPollingInterval);
        response =
            'HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n'
            'content-length: ${body.length}\r\n\r\n$body';
        release.complete();
      });

      for (final interval in [Duration.zero, const Duration(minutes: 1)]) {
        test('starting after a context change has its features makes no '
            'other request ($interval)', () async {
          final connection = connect(mode, interval);
          await connection.setContext(
            _context('chicken'),
            const Duration(seconds: 2),
          );
          await connection.start(context: _context('chicken'));
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(requests, hasLength(1));
          expect(connection.repository.getString('who'), 'chicken');
        });

        for (final startFirst in [true, false]) {
          for (final fails in [false, true]) {
            test('starting and changing the context at once asks once for it '
                '($interval, ${startFirst ? 'start' : 'context'} first'
                '${fails ? ', failing' : ''})', () async {
              if (fails) {
                response =
                    'HTTP/1.1 503 Unavailable\r\ncontent-length: 0\r\n\r\n';
              }
              final connection = connect(mode, interval);
              Future<void> change() => connection.setContext(
                _context('chicken'),
                const Duration(milliseconds: 200),
              );
              await Future.wait([
                if (startFirst) connection.start(),
                change(),
                if (!startFirst) connection.start(),
              ]);
              await Future<void>.delayed(const Duration(milliseconds: 50));
              expect(
                requests.where((r) => r.contains('chicken')),
                hasLength(1),
              );
              if (!fails) {
                expect(connection.repository.getString('who'), 'chicken');
              }
            });
          }
        }

        test(
          'quick context changes ask only for the last ($interval)',
          () async {
            final connection = connect(mode, interval);
            await connection.start(context: _context('pastry'));
            await Future.wait([
              for (final user in ['kwong', 'fiona', 'chicken'])
                connection.setContext(
                  _context(user),
                  const Duration(seconds: 2),
                ),
            ]);
            await Future<void>.delayed(const Duration(milliseconds: 50));
            expect(requests, hasLength(2));
          },
        );

        test(
          '20 callers share a context change that fails ($interval)',
          () async {
            final connection = connect(mode, interval);
            await connection.start(context: _context('pastry'));
            response = 'HTTP/1.1 503 Unavailable\r\ncontent-length: 0\r\n\r\n';
            final results = await Future.wait([
              for (var i = 0; i < 20; i++)
                connection.setContext(
                  _context('chicken'),
                  const Duration(milliseconds: 150),
                ),
            ]);
            expect(requests, hasLength(2));
            expect(results.toSet(), {Readyness.Stale});
          },
        );
      }

      for (final fails in [false, true]) {
        test("starting for another context does not present the last one's "
            "features as its own${fails ? ', when it fails' : ''}", () async {
          final connection = connect(mode, const Duration(minutes: 1));
          await connection.setContext(
            _context('chicken'),
            const Duration(seconds: 2),
          );
          expect(connection.repository.readyness, Readyness.Ready);
          release = Completer();
          response = fails
              ? 'HTTP/1.1 503 Unavailable\r\ncontent-length: 0\r\n\r\n'
              : response.replaceFirst('"value":"chicken"', '"value":"durians"');
          final started = connection.startAndWait(
            const Duration(milliseconds: 300),
            context: _context('kwong'),
          );
          expect(connection.contextChangePending, true);
          expect(connection.repository.readyness, Readyness.Stale);
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(connection.contextChangePending, true);
          release.complete();
          expect(await started, fails ? Readyness.Stale : Readyness.Ready);
          expect(connection.contextChangePending, fails);
          expect(requests.where((r) => r.contains('kwong')), hasLength(1));
          if (!fails) expect(connection.repository.getString('who'), 'durians');
        });
      }

      if (mode == FeatureHubUpdateMode.passivePolling) {
        test('a read and a context change at once ask once for it', () async {
          final connection = connect(mode, const Duration(milliseconds: 5));
          await connection.start(context: _context('pastry'));
          // (long enough for the read to ask)
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await connection.refreshIfStale();
          expect(requests, hasLength(2));
          await Future<void>.delayed(const Duration(milliseconds: 20));
          final read = connection.refreshIfStale();
          await connection.setContext(
            _context('chicken'),
            const Duration(seconds: 2),
          );
          await read;
          expect(requests.where((r) => r.contains('chicken')), hasLength(1));
          expect(connection.repository.getString('who'), 'chicken');
        });
      }
    });
  }
}
