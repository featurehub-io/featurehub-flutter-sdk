// What a server says about an error is not logged, as it can repeat the
// request's URL (featurehub-protocol.yaml featurehub_edge.request_url.in_logs;
// conformance errors-in-logs, version-not-a-number).
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_common/src/transport/safe_text.dart'
    show safeText, withSafeErrors;
import 'package:featurehub_sse_client/featurehub_sse_client.dart'
    show ReconnectPolicy;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

const _secrets = ['fwend-key', 'char-siu', 'isaan', 'contextSha', 'lingling'];

void main() {
  for (final (status, type) in [
    (503, 'text/URL'),
    (200, 'text/URL'),
    (200, 'URL'),
    (200, 'text/html; a="URL"'),
  ]) {
    for (final mode in FeatureHubUpdateMode.values) {
      if (status == 200 && mode != FeatureHubUpdateMode.streaming) continue;
      test('$status, a type of $type, ${mode.name}', () async {
        final said = <String>[];
        final level = Logger.root.level;
        Logger.root.level = Level.ALL;
        final sub = Logger.root.onRecord.listen(
          (r) => said.add('${r.message} ${r.error ?? ''}'),
        );
        addTearDown(() async {
          await sub.cancel();
          Logger.root.level = level;
        });
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);
        server.listen((socket) {
          final request = StringBuffer();
          socket.listen((data) {
            request.write(latin1.decode(data));
            final text = '$request';
            if (!text.contains('\r\n\r\n')) return;
            final path = text.split(' ')[1];
            socket.write(
              'HTTP/1.1 $status Cannot GET $path\r\n'
              'Content-Type: ${type.replaceAll('URL', path)}\r\n'
              'Content-Length: 2\r\nConnection: close\r\n\r\n[]',
            );
            socket.flush().then((_) => socket.close()).ignore();
          }, onError: (_) {});
        });
        final host = 'http://127.0.0.1:${server.port}/juad?token=char-siu';
        final connection = FeatureHubConnection(
          host: host,
          apiKey: 'default/env/fwend-key',
          mode: mode,
          pollInterval: const Duration(minutes: 1),
          reconnectPolicy: const ReconnectPolicy(
            delay: Duration(milliseconds: 1),
            serverErrorDelay: Duration(milliseconds: 1),
            maxAttempts: 1,
          ),
        );
        connection.repository.connectionFailedStream.listen(
          (f) => said.add('$f'),
        );
        await connection.startAndWait(
          const Duration(milliseconds: 400),
          context: mapEvaluationContext({
            'targetingKey': 'lingling',
            'region': 'isaan',
          }),
        );
        await connection.close();
        final updater = FeatureHubFeatureUpdater(
          host: host,
          apiKey: 'default/env/fwend-key',
        );
        final result = await updater.update('tofu', FeatureUpdate.lock(true));
        updater.close();
        said.add('$result ${result.error}');

        if (status != 200) expect(said.join('\n'), contains('$status'));
        for (final text in said) {
          for (final secret in _secrets) {
            expect(text, isNot(contains(secret)));
          }
        }
      });
    }
  }

  group('an answer of the wrong shape is not quoted:', () {
    for (final body in [
      ['always-wonder'],
      [
        {'features': 'always-wonder'},
      ],
    ]) {
      test('$body', () {
        expect(
          () => FeatureHubRestClient.featuresFromEnvironments(body),
          throwsA(
            isA<FormatException>().having(
              (e) => '$e',
              'text',
              isNot(contains('wonder')),
            ),
          ),
        );
      });
    }
  });

  for (final quote in ['"', "'", '<', '>']) {
    for (final url in ['http://edge/juad', 'edge/features/juad', 'edge/juad']) {
      test('a $quote in the query of $url does not end what is left out', () {
        for (final text in [
          'no answer from $url?a=$quote&token=lingling',
          'no answer from $quote$url?a=${quote}isaan$quote&token=lingling$quote now',
          'x=${quote}http://edge/$quote,token=lingling',
        ]) {
          final safe = safeText(text);
          expect(safe, isNot(contains('lingling')));
          expect(safe, isNot(contains('isaan')));
        }
        expect(
          safeText('from ${quote}http://edge:80$quote now'),
          contains('http://edge:80'),
        );
      });
    }
  }

  test('a timeout whose message is not safe is still a timeout', () async {
    const limit = Duration(seconds: 1);
    for (final (message, safe) in [
      ('lingling%20isaan', '...'),
      (
        'no answer from http://edge/x?a=lingling',
        'no answer from http://edge/...',
      ),
      (null, null),
    ]) {
      await expectLater(
        withSafeErrors<void>(() => throw TimeoutException(message, limit)),
        throwsA(
          isA<TimeoutException>()
              .having((e) => e.message, 'message', safe)
              .having((e) => e.duration, 'duration', limit),
        ),
      );
    }
  });

  group('a version that is not a number', () {
    Map<String, Object?> feature(String key, Object? version) => {
      'id': key,
      'key': key,
      'version': version,
      'type': 'STRING',
      'value': 'uni',
    };
    for (final version in ['kwong', '5', true, null]) {
      test('${version.runtimeType} $version', () {
        final repo = ClientFeatureRepository();
        addTearDown(repo.shutdown);
        repo.notify(SSEResultState.features, [
          feature('ling', 2),
          feature('orm', version),
        ]);
        repo.notify(SSEResultState.feature, feature('ling', version));
        expect(repo.availableFeatures, ['ling']);
        expect(repo.feature('ling').version, 2);
        expect(
          decodeFeatureStates([
            feature('ling', 2),
            feature('orm', version),
          ]).map((f) => f.key),
          ['ling'],
        );
        expect(
          () => FeatureSnapshot.from([
            feature('ling', 2),
            feature('orm', version),
          ]),
          throwsFormatException,
        );
      });
    }
  });
}
