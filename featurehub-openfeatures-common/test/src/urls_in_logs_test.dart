// No log, error or event message has a URL's query, user and password, or API
// key (featurehub-protocol.yaml featurehub_edge.request_url.in_logs;
// conformance urls-in-logs).
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_sse_client/featurehub_sse_client.dart'
    show ReconnectPolicy;
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:openapi_dart_common/openapi.dart' show ApiException;
import 'package:test/test.dart';

const _apiKey = 'default/kohn-kaen/fwend-key';
const _secrets = [
  'chago', // the host's user
  'kwong-pastry', // and password
  'char-siu', // its token
  'fwend-key',
  'lingling', // the user's context
  'isaan',
  'contextSha',
  'xfeaturehub',
];

/// An HTTP client that names the URL in its errors, as many do.
class _Naming extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      throw http.ClientException('no route to ${request.url}', request.url);
}

void main() {
  late HttpServer server;
  late int status;

  /// Answer 200, with the request's URL as the body.
  late bool echo;
  late List<String> said;

  setUp(() async {
    status = 200;
    echo = false;
    said = [];
    final level = Logger.root.level;
    Logger.root.level = Level.ALL;
    final sub = Logger.root.onRecord.listen(
      (r) => said.add('${r.message} ${r.error ?? ''} ${r.stackTrace ?? ''}'),
    );
    addTearDown(() async {
      await sub.cancel();
      Logger.root.level = level;
    });
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      if (status == 0) {
        // no answer: the client's error names the URL
        (await response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
      response.statusCode = status;
      final streaming =
          request.headers.value('accept')?.contains('event-stream') ?? false;
      if (status != 200) {
        // as many servers do
        response.write('Cannot ${request.method} ${request.uri}');
      } else if (echo) {
        response.write('${request.requestedUri}');
      } else if (streaming) {
        response.headers.contentType = ContentType('text', 'event-stream');
        response.write('event: features\ndata: []\n\n');
      } else {
        response.write('[]');
      }
      await response.close();
    });
  });
  tearDown(() => server.close(force: true));

  String host(String at) => 'http://chago:kwong-pastry@$at/juad?token=char-siu';

  void nothingSecret() {
    for (final text in said) {
      for (final secret in _secrets) {
        // (host names are written in lowercase)
        expect(text.toLowerCase(), isNot(contains(secret.toLowerCase())));
      }
    }
  }

  final context = mapEvaluationContext({
    'targetingKey': 'lingling',
    'region': 'isaan',
  });

  for (final (outcome, answer) in [
    ('succeeding', 200),
    ('answered with its URL', -2),
    ('rejected', 403),
    ('failing', 503),
    ('cut off', 0),
    ('not connecting', null),
    ('a URL the client refuses', -1),
  ]) {
    group(outcome, () {
      late String at;
      setUp(() async {
        status = answer == null || answer < 0 ? 200 : answer;
        echo = answer == -2;
        at = '127.0.0.1:${server.port}';
        if (answer == null) await server.close(force: true);
        if (answer == -1) at = '127.0.0.1:not-a-port';
      });

      for (final mode in FeatureHubUpdateMode.values) {
        for (final own in [
          false,
          if (mode != FeatureHubUpdateMode.streaming) true,
        ]) {
          test(
            '${own ? 'your own server' : 'FeatureHub'}, ${mode.name}',
            () async {
              FeatureHubConnection? connection;
              try {
                connection = FeatureHubConnection(
                  host: own ? null : host(at),
                  apiKey: own ? null : _apiKey,
                  featuresUrl: own ? host(at) : null,
                  mode: mode,
                  pollInterval: const Duration(minutes: 1),
                  reconnectPolicy: const ReconnectPolicy(
                    delay: Duration(milliseconds: 1),
                    maxAttempts: 1,
                  ),
                );
                said.add(connection.sourceDescription);
                await connection.startAndWait(
                  const Duration(milliseconds: 300),
                  context: context,
                );
              } catch (e) {
                said.add('$e');
              }
              await connection?.close();
              expect(said, isNotEmpty);
              nothingSecret();
            },
          );
        }
      }

      test('a request made directly', () async {
        final repository = ClientFeatureRepository();
        addTearDown(repository.shutdown);
        for (final request in [
          () => FeatureHubRestClient(host(at), [_apiKey], repository).request(),
          () => FeatureSnapshotClient(host(at), repository).request(),
        ]) {
          context.applyTo(repository.clientContext);
          repository.clientContext.build();
          try {
            await request();
          } catch (e) {
            said.add('$e');
          }
        }
        nothingSecret();
      });

      test('an update', () async {
        final updater = FeatureHubFeatureUpdater(
          host: host(at),
          apiKey: _apiKey,
        );
        final result = await updater.update('tofu', FeatureUpdate.lock(true));
        updater.close();
        said.add('$result ${result.error}');
        nothingSecret();
      });
    });
  }

  /// [error] in full: its text, and all it holds of what caused it.
  String inFull(Object? error) => switch (error) {
    null => '',
    FormatException(:final source) => '$error $source',
    ArgumentError(:final invalidValue) => '$error $invalidValue',
    ApiException(:final innerException) =>
      '$error ${inFull(innerException)} ${error.stackTrace}',
    DioException(error: final cause) => '$error ${inFull(cause)}',
    _ => '$error',
  };

  group('a host that is not a valid URL:', () {
    const rest = 'chago:kwong-pastry@edge/juad?token=char-siu';
    for (final invalid in [
      rest,
      'edge',
      // a password without its @ and host name, read as the port
      // (nothing tells its user from a host)
      'http://juad:kwong-pastry/juad?token=char-siu',
      'http://juad:kwong-pastry/juad',
      'http://juad:kwong-pastry',
      'http://juad:4kwong-pastry/juad',
      'juad:kwong-pastry/juad?token=char-siu',
      'juad:kwong-pastry/juad',
      'juad:kwong-pastry',
      'chago:kwong-pastry@edge',
      'http://juad:1/kwong-pastry@edge',
      'http://juad:1/kwong-pastry@edge/juad?token=char-siu',
      'juad:1/kwong-pastry@edge',
      'http:/chago:kwong-pastry@edge',
      'http:chago:kwong-pastry@edge',
      'http:chago:kwong-pastry@edge/juad?token=char-siu',
      'http:juad:kwong-pastry',
      // one with a ?, # or / in it, and one read as the host name
      'http://juad:1/kwong-pastry?x@edge',
      'http://juad:kwong-pastry/x@edge/juad?token=char-siu',
      'http://juad:kwong/-pastry@edge/juad?token=char-siu',
      'http://juad:1/kwong-pastry#x@edge',
      'http://juad:1/kwong-pastry%40edge',
      'http://kwong-pastry%40edge/',
      'http://kwong-pastry%40edge',
      'http://kwong-pastry%2Fx%40edge:80/juad?token=char-siu',
      'http://kwong-pastry%2Fx/juad',
      'http://Kwong-Pastry%C3%A9/juad',
      'Kwong-Pastry%C3%A9/juad',
      'kwong-pastry%2Fx/juad',
      'kwong-pastry%40edge/juad',
      'kwong-pastry%40edge',
      'http://juad:1/kwong-pastry?x%40edge/juad',
      'http://tofu@juad:1/kwong-pastry@edge',
      'http://tofu@juad:1/kwong-pastry?x@edge',
      'juad:1/kwong-pastry?x@edge',
      'juad:1/kwong-pastry%40edge',
      'juad://kwong-pastry/juad',
      'juad://kwong-pastry',
      '//kwong-pastry/juad',
      '//kwong-pastry',
      'http:/juad:kwong-pastry/juad',
      'edge/juad',
      '',
      '/juad',
      'http://',
      'http:/$rest',
      'http//$rest',
      '://$rest',
      '//$rest',
      'ht tp://$rest',
      'ftp://$rest',
      'http://[$rest',
      'http://chago:kwong-pastry@ed ge/juad?token=char-siu',
      'http://chago:kwong-pastry@/juad?token=char-siu',
      'http://chago:kwong-pastry@edge:chago/juad?token=char-siu',
      'http://chago:kwong-pastry%@edge/%zz?token=char-siu',
    ]) {
      for (final (name, use) in <(String, Future<Object?> Function())>[
        for (final mode in FeatureHubUpdateMode.values)
          for (final own in [
            false,
            if (mode != FeatureHubUpdateMode.streaming) true,
          ])
            (
              '${own ? 'your own server' : 'FeatureHub'}, ${mode.name}',
              () async {
                final connection = FeatureHubConnection(
                  host: own ? null : invalid,
                  apiKey: own ? null : _apiKey,
                  featuresUrl: own ? invalid : null,
                  mode: mode,
                  pollInterval: Duration.zero,
                  reconnectPolicy: const ReconnectPolicy(
                    delay: Duration(milliseconds: 1),
                    maxAttempts: 1,
                  ),
                );
                addTearDown(connection.close);
                said.add(connection.sourceDescription);
                return connection.startAndWait(
                  const Duration(milliseconds: 150),
                  context: context,
                );
              },
            ),
        for (final own in [false, true])
          (
            'a request made directly to ${own ? 'your own' : 'FeatureHub'}',
            () async {
              final repository = ClientFeatureRepository();
              addTearDown(repository.shutdown);
              context.applyTo(repository.clientContext);
              repository.clientContext.build();
              await (own
                  ? FeatureSnapshotClient(invalid, repository).request()
                  : FeatureHubRestClient(invalid, [
                      _apiKey,
                    ], repository).request());
              return null;
            },
          ),
        (
          'an update',
          () async {
            final updater = FeatureHubFeatureUpdater(
              host: invalid,
              apiKey: _apiKey,
            );
            addTearDown(updater.close);
            final result = await updater.update(
              'tofu',
              FeatureUpdate.lock(true),
            );
            said.add(inFull(result.error));
            return result;
          },
        ),
      ]) {
        test('$invalid, $name', () async {
          await runZoned(
            () async {
              try {
                said.add('${await use()}');
              } catch (e, s) {
                said.add('${inFull(e)} $s');
              }
            },
            zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => said.add(line),
            ),
          );
          expect(said, isNotEmpty);
          nothingSecret();
        });
      }
    }
  });

  test('another library naming the URL when streaming', () async {
    final connection = FeatureHubConnection(
      host: host('127.0.0.1:${server.port}'),
      apiKey: _apiKey,
      httpClient: _Naming(),
      reconnectPolicy: const ReconnectPolicy(
        delay: Duration(milliseconds: 1),
        maxAttempts: 1,
      ),
    );
    await connection.startAndWait(
      const Duration(milliseconds: 200),
      context: context,
    );
    await connection.close();
    expect(said.join(), contains('no route to'));
    nothingSecret();
  });

  test('a dio of the application naming it', () async {
    final dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) =>
              throw StateError('blocked ${options.uri}'),
        ),
      );
    final connection = FeatureHubConnection(
      host: host('127.0.0.1:${server.port}'),
      apiKey: _apiKey,
      dio: dio,
      mode: FeatureHubUpdateMode.passivePolling,
    );
    await connection.startAndWait(
      const Duration(milliseconds: 200),
      context: context,
    );
    await connection.close();
    expect(said.join(), contains('blocked'));
    nothingSecret();
  });

  // A damaged answer can have the request's URL anywhere in a feature.
  group('a feature with the URL as its', () {
    const url =
        'http://chago:kwong-pastry@edge/features?apiKey=$_apiKey&token=char-siu';
    final whole = <String, Object?>{
      'id': '1',
      'key': 'tofu',
      'version': 1,
      'type': 'STRING',
      'value': 'uni',
      'l': false,
    };
    final damaged = <(String, Object?)>[
      for (final field in whole.keys) (field, {...whole, field: url}),
      for (final field in whole.keys)
        if (field != 'key')
          ('key, without its $field', {...whole, 'key': url}..remove(field)),
      ('whole, a text', url),
    ];
    for (final (name, feature) in damaged) {
      for (final mode in FeatureHubUpdateMode.values) {
        for (final own in [
          false,
          if (mode != FeatureHubUpdateMode.streaming) true,
        ]) {
          test('$name (${own ? 'your own server' : 'FeatureHub'}, '
              '${mode.name})', () async {
            await server.close(force: true);
            server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
            server.listen((request) async {
              final response = request.response;
              if (mode == FeatureHubUpdateMode.streaming) {
                response.headers.contentType = ContentType(
                  'text',
                  'event-stream',
                );
                response.write(
                  'event: features\ndata: ${jsonEncode([feature])}\n\n'
                  'event: feature\ndata: ${jsonEncode(feature)}\n\n'
                  'event: delete_feature\ndata: ${jsonEncode(feature)}\n\n'
                  'event: config\ndata: ${jsonEncode({'char-siu': url})}\n\n',
                );
              } else {
                response.write(
                  jsonEncode(
                    own || feature == url
                        ? [feature]
                        : [
                            {
                              'id': 'env',
                              'features': [feature],
                            },
                          ],
                  ),
                );
              }
              await response.close();
            });
            final at = 'http://127.0.0.1:${server.port}/juad';
            final connection = FeatureHubConnection(
              host: own ? null : at,
              apiKey: own ? null : _apiKey,
              featuresUrl: own ? at : null,
              mode: mode,
              pollInterval: const Duration(minutes: 1),
            );
            await connection.startAndWait(
              const Duration(milliseconds: 150),
              context: context,
            );
            connection.repository.rawFeatureUpdates.listen(
              (update) => said.add('$update'),
            );
            // as an update of its own, and from a store
            connection.repository
              ..notify(SSEResultState.feature, feature)
              ..notify(SSEResultState.deleteFeature, feature);
            try {
              decodeFeatureStates([feature]);
            } catch (e) {
              said.add('$e');
            }
            await pumpEventQueue();
            await connection.close();
            nothingSecret();
          });
        }
      }
    }
  });
}
