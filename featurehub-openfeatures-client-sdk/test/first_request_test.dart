// With a server-evaluated key the first request, or stream, has the context the
// provider is initialised with, and is the only one; a flag read before that
// asks for nothing (featurehub-protocol.yaml
// providers.initialisation.first_request; conformance
// first-request-has-context, read-before-initialisation).
@TestOn('vm')
library;

import 'dart:io';

import 'package:featurehub_openfeatures_client_sdk/featurehub_openfeatures_client_sdk.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    as fh;
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';
import 'package:test/test.dart';

void main() {
  for (final mode in fh.FeatureHubUpdateMode.values) {
    for (final interval in [Duration.zero, const Duration(minutes: 1)]) {
      final streaming = mode == fh.FeatureHubUpdateMode.streaming;
      if (streaming && interval == Duration.zero) continue;
      test('${mode.name}, every $interval', () async {
        final contexts = <String?>[];
        final shas = <String?>[];
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          final query = request.uri.queryParameters;
          contexts.add(
            request.headers.value('x-featurehub') ?? query['xfeaturehub'],
          );
          shas.add(query['contextSha']);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (streaming) {
            request.response.headers.contentType = ContentType(
              'text',
              'event-stream',
            );
            request.response.bufferOutput = false;
            request.response.write('event: features\ndata: []\n\n');
            return;
          }
          request.response.write('[]');
          await request.response.close();
        });
        final provider = FeatureHubProvider(
          host: 'http://127.0.0.1:${server.port}',
          apiKey: 'default/env/key',
          mode: mode,
          pollInterval: interval,
        );
        addTearDown(provider.shutdown);

        final early = provider.resolveStringValue(
          'tofu',
          'the default',
          EvaluationContext(
            targetingKey: 'ling',
            attributes: const {'plan': 'paid'},
          ),
        );
        expect(early.value, 'the default');
        expect(early.errorCode, ErrorCode.providerNotReady);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(contexts, isEmpty);

        await provider.initialize(
          EvaluationContext(
            targetingKey: 'ling',
            attributes: const {'plan': 'paid'},
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(contexts, ['plan=paid,userkey=ling']);
        expect(shas.single, isNot(anyOf(isNull, '0')));
      });
    }
  }
}
