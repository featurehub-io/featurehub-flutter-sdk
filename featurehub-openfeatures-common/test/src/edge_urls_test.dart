// conformance: request-urls. What a real server receives: every API key, a host's own query string
// (featurehub-protocol.yaml featurehub_edge.query_parameters.host_query,
// api_key_encoding, feature_updates.request.url), and the features of every environment.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_common/src/transport/edge_request.dart';
import 'package:test/test.dart';

const _json = 'content-type: application/json';

void main() {
  test('a host query that is not well encoded is accepted', () {
    final host = EdgeHost('https://edge.example.com?50%=juad&api%4Bey=x');
    expect(host.query, '50%25=juad');
  });

  late ServerSocket server;
  late List<String> requests;
  late String host;

  /// The features of each environment, and what each request is sent.
  final body = jsonEncode([
    for (final (id, key) in [('ling-env', 'pastry'), ('orm-env', 'tofu')])
      {
        'id': id,
        'features': [
          {
            'id': 'f-$key',
            'key': key,
            'version': 1,
            'type': 'STRING',
            'value': id,
          },
        ],
      },
  ]);

  /// The first line of a request, as sent: the target, undecoded.
  String target(int i) => requests[i].split('\r\n').first.split(' ')[1];

  setUp(() async {
    requests = [];
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    host = 'http://127.0.0.1:${server.port}';
    server.listen((socket) {
      socket.done.ignore();
      socket.listen((data) {
        final text = String.fromCharCodes(data);
        // (a PUT's body may come on its own)
        if (!text.contains(' HTTP/1.1\r\n')) return;
        requests.add(text);
        final stream = text.startsWith('GET') && !text.contains('apiKey=');
        socket.write(
          stream
              ? 'HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n'
                    'event: ack\ndata: {}\n\n'
              : 'HTTP/1.1 200 OK\r\n$_json\r\nconnection: close\r\n'
                    'content-length: ${body.length}\r\n\r\n$body',
        );
        if (!stream) unawaited(socket.flush().then((_) => socket.close()));
      }, onError: (_) {});
    });
  });
  tearDown(() => server.close());

  test('a poll sends every API key, in order, and holds the features of '
      'every environment', () async {
    final repository = ClientFeatureRepository();
    await FeatureHubRestClient(host, [
      'ling/one*key',
      'orm/two*key',
      'fiona/three*key',
    ], repository).request();
    // one form for every SDK, as a CDN keys on the URL as sent
    // (api_key_encoding): / encoded, * as it is
    expect(
      target(0),
      '/features?apiKey=ling%2Fone*key&apiKey=orm%2Ftwo*key'
      '&apiKey=fiona%2Fthree*key&contextSha=0&sdk_version=2',
    );
    expect(repository.getString('pastry'), 'ling-env');
    expect(repository.getString('tofu'), 'orm-env');
  });

  const common =
      'tenant=omu%26co&team=kwong%20pastry&team=chago&flag&tenant=fwend';
  // a parameter of the SDK's own in the host's query is not sent twice
  const own = '&sdk_version=1&contextSha=x&apiKey=other&xfeaturehub=y';
  // conformance: request-urls.escapes. Dart's Uri rewrites these escapes
  const escapes = 't=%7e%7E%41%2d%e0+x%20&flag&t=2';
  for (final (slash, query) in [
    for (final slash in ['', '/']) ...[(slash, common), (slash, escapes)],
  ]) {
    group('a host with the query $query (${slash.isEmpty ? 'no ' : ''}'
        'slash)', () {
      late String edge;
      setUp(() => edge = '$host/edge$slash?$query$own');

      test('polling', () async {
        await FeatureHubRestClient(edge, [
          'env/key',
        ], ClientFeatureRepository()).request();
        expect(
          target(0),
          '/edge/features?$query&apiKey=env%2Fkey&contextSha=0&sdk_version=2',
        );
      });

      test('polling, through a connection', () async {
        final connection = FeatureHubConnection(
          host: edge,
          apiKey: 'env/ling*orm',
          mode: FeatureHubUpdateMode.passivePolling,
          pollInterval: Duration.zero,
        );
        addTearDown(connection.close);
        await connection.start();
        expect(
          target(0),
          '/edge/features?$query&apiKey=env%2Fling*orm&contextSha=0'
          '&sdk_version=2',
        );
      });

      test('streaming', () async {
        final connection = FeatureHubConnection(
          host: edge,
          apiKey: 'env/key',
          mode: FeatureHubUpdateMode.streaming,
        );
        addTearDown(connection.close);
        await connection.start();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(
          target(0),
          '/edge/features/env/key?$query&contextSha=0&sdk_version=2',
        );
      });

      test('the feature updater', () async {
        final updater = FeatureHubFeatureUpdater(
          host: edge,
          apiKey: 'env/key',
          headers: {'x-shop': 'juad'},
        );
        addTearDown(updater.close);
        final result = await updater.update(
          'char-siu/bun ?#%',
          const FeatureUpdate.value(true),
        );
        expect(result.outcome, FeatureUpdateOutcome.applied);
        expect(
          target(0),
          '/edge/features/env/key/char-siu%2Fbun%20%3F%23%25?$query',
        );
        expect(requests[0].toLowerCase(), contains('x-shop: juad'));
      });
    });
  }
}
