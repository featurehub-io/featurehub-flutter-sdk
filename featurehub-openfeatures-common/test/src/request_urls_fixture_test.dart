// conformance: request-urls.fixture. Every SDK sends the same URLs, so they
// share a CDN's cache (featurehub-protocol.yaml featurehub_edge.request_url,
// feature-snapshot-protocol.yaml client.request.url_construction).
// fixtures/request_urls.json is copied, unchanged, from featurehub-sdk-docs.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_common/src/transport/edge_request.dart';
import 'package:http/io_client.dart';
import 'package:test/test.dart';

void main() {
  final fixture =
      jsonDecode(File('test/src/fixtures/request_urls.json').readAsStringSync())
          as Map<String, dynamic>;
  late ServerSocket server;
  late String host;
  late Completer<String> received;

  setUp(() async {
    received = Completer();
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    host = 'http://127.0.0.1:${server.port}';
    server.listen((socket) {
      socket.done.ignore();
      socket.listen((data) {
        final text = String.fromCharCodes(data);
        if (received.isCompleted || !text.contains(' HTTP/1.1\r\n')) return;
        // the target as it arrives: a Uri would rewrite it
        received.complete(text.split(' ')[1]);
        socket.write(
          'HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n'
          'connection: close\r\ncontent-length: 2\r\n\r\n[]',
        );
        unawaited(socket.flush().then((_) => socket.close()));
      }, onError: (_) {});
    });
  });
  tearDown(() => server.close());

  /// Connects to the test's server whatever the URL's host, so the fixture's
  /// hosts are used as they are.
  HttpClient toServer() =>
      HttpClient()
        ..connectionFactory = (uri, proxyHost, proxyPort) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, server.port);

  Dio dio() =>
      Dio()
        ..httpClientAdapter = IOHttpClientAdapter(createHttpClient: toServer);

  /// The target a request for [url] has.
  String target(String url) =>
      url.replaceFirst(RegExp(r'^https?://[^/?]+'), '');

  Future<String> sent() => received.future.timeout(const Duration(seconds: 5));

  ClientFeatureRepository repositoryFor(Map<String, dynamic> entry) {
    final repository = ClientFeatureRepository();
    (entry['context'] as Map<String, dynamic>).forEach(
      (name, values) =>
          repository.clientContext.attrs(name, (values as List).cast()),
    );
    repository.clientContext.build();
    return repository;
  }

  for (final entry in (fixture['edge'] as List).cast<Map<String, dynamic>>()) {
    group(entry['name'], () {
      final keys = (entry['api_keys'] as List).cast<String>();

      test('polling', () async {
        await FeatureHubRestClient(
          entry['host'] as String,
          keys,
          repositoryFor(entry),
          dio: dio(),
        ).request();
        expect(await sent(), target(entry['poll'] as String));
      });
      // only polling takes several keys
      if (keys.length > 1) return;

      test('streaming', () async {
        final connection = FeatureHubConnection(
          host: entry['host'] as String,
          apiKey: keys.single,
          httpClient: IOClient(toServer()),
          repository: repositoryFor(entry),
          mode: FeatureHubUpdateMode.streaming,
        );
        addTearDown(connection.close);
        await connection.start();
        expect(await sent(), target(entry['stream'] as String));
      });

      test('streaming in a browser', () {
        final header = repositoryFor(entry).clientContext.generateHeader();
        final evaluatedHere = keys.single.contains('*');
        if (!evaluatedHere) expect(header, entry['x_featurehub']);
        expect(
          EdgeHost(entry['host'] as String).streamUrl(
            keys.single,
            xFeatureHubHeader: evaluatedHere ? null : header,
            xfeaturehub: true,
          ),
          entry['browser_stream'],
        );
      });

      test('the updater', () async {
        final updater = FeatureHubFeatureUpdater(
          host: entry['host'] as String,
          apiKey: keys.single,
          dio: dio(),
        );
        addTearDown(updater.close);
        await updater.update(
          entry['feature_key'] as String,
          const FeatureUpdate.lock(true),
        );
        expect(await sent(), target(entry['update'] as String));
      });
    });
  }

  for (final entry
      in (fixture['snapshot'] as List).cast<Map<String, dynamic>>()) {
    test('snapshot: ${entry['name']}', () async {
      await FeatureSnapshotClient(
        entry['url'] as String,
        repositoryFor(entry),
        dio: dio(),
      ).request();
      expect(await sent(), target(entry['request'] as String));
    });
  }

  // request_url.steps (base and names), not in the fixture
  test("the host's path is sent as given", () async {
    await FeatureHubRestClient('$host/%7eedge/%41', [
      'env/ling*orm',
    ], ClientFeatureRepository()).request();
    expect(
      await sent(),
      '/%7eedge/%41/features?apiKey=env%2Fling*orm&contextSha=0&sdk_version=2',
    );
  });

  test('a name that cannot be decoded is kept', () async {
    await FeatureHubRestClient('$host/?%e0=1&50%=x', [
      'env/ling*orm',
    ], ClientFeatureRepository()).request();
    expect(
      await sent(),
      '/features?%e0=1&50%25=x&apiKey=env%2Fling*orm&contextSha=0&sdk_version=2',
    );
  });
}
