import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub.dart';
import 'package:mocktail/mocktail.dart';
import 'package:openapi_dart_common/openapi.dart';
import 'package:test/test.dart';

class _MockFeatureRepository extends Mock implements ClientFeatureRepository {
  @override
  final ClientContext clientContext = ClientContext();
}

void main() {
  late FeatureHubRestClient config;
  late _MockFeatureRepository repository;

  setUp(() {
    repository = _MockFeatureRepository();
    config = FeatureHubRestClient(
      'http://localhost',
      ['123'],
      repository,
      timeout: 360,
    );
  });

  test("an environment's pollInterval replaces the timeout", () async {
    final data = Stream.value(
      utf8.encode('[{"id": "1", "features": [], "pollInterval": 20}]'),
    );
    await config.decodeResponse(ApiResponse(200, {}, data));
    expect(config.timeoutInSeconds, 20);
  });

  test('A 236 will stop updating', () async {
    final data = Stream.value(
      utf8.encode('[{"id": "1", "features": [], "pollInterval": 20}]'),
    );
    final response = ApiResponse(236, {}, data);
    final expireTime = config.whenNextPollAllowed;

    expect(expireTime.isBefore(DateTime.now()), true);

    await config.decodeResponse(response);

    // the new whenNextPollAllowed should be 20 seconds after the last time we set it
    expect(
      config.whenNextPollAllowed.isBefore(
        expireTime.add(Duration(seconds: 22)),
      ),
      true,
    );
    expect(config.isConnectionDead, true);
    // the features are loaded, then the environment reported stale
    verifyInOrder([
      () => repository.notify(SSEResultState.features, any()),
      () => repository.markEnvironmentStale(),
    ]);
  });

  test('A 200 wont stop updating', () async {
    final data = Stream.value(utf8.encode('[{"id": "1", "features": []}]'));
    final response = ApiResponse(200, {
      'cache-control': ['blah, max-age=20, blah', 'blah'],
    }, data);
    await config.decodeResponse(response);
    expect(config.isConnectionDead, false);
    verifyNever(() => repository.markEnvironmentStale());
  });

  test('a response to a request that timed out is not loaded', () async {
    // the first request is answered late, with the features as they were
    // before 'orm' was added; the second at once, with 'orm'
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var requests = 0;
    final lateAnswered = Completer<void>();
    server.listen((request) async {
      final first = requests++ == 0;
      final features = [
        {
          'id': 'l1',
          'key': 'ling',
          'version': 1,
          'type': 'BOOLEAN',
          'value': true,
        },
        if (!first)
          {
            'id': 'o1',
            'key': 'orm',
            'version': 1,
            'type': 'BOOLEAN',
            'value': true,
          },
      ];
      if (first) await Future<void>.delayed(const Duration(milliseconds: 300));
      request.response
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode([
            {'id': 'env', 'features': features},
          ]),
        );
      await request.response.close();
      if (first) lateAnswered.complete();
    });

    final repo = ClientFeatureRepository();
    final client = FeatureHubRestClient(
      'http://${server.address.host}:${server.port}',
      ['default/env/kwong'],
      repo,
      requestTimeout: const Duration(milliseconds: 100),
      // without Dio's own receive timeout, so the late response arrives
      dio: Dio(),
    );

    await expectLater(
      client.request(force: true),
      throwsA(isA<TimeoutException>()),
    );
    await client.request(force: true);
    expect(repo.feature('orm').exists, isTrue);

    await lateAnswered.future;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(repo.feature('orm').exists, isTrue);

    repo.shutdown();
    await server.close(force: true);
  }, testOn: 'vm');
}
