// A provider whose source stopped for good is ready again once another
// connection has replaced that one and its features have arrived
// (featurehub-protocol.yaml transport.replaced_connection.starts_afresh;
// conformance replaced-connection-starts-afresh).
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart' show SSEResultState;
import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    show FeatureHubConnection, Readyness;
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:openfeature_dart_server_sdk/feature_provider.dart';
import 'package:openfeature_dart_server_sdk/provider_lifecycle.dart';
import 'package:test/test.dart';

const _wait = Duration(seconds: 5);

/// One user, whose plan changes.
EvaluationContext _plan(String plan) =>
    EvaluationContext(attributes: {'targetingKey': 'ling', 'plan': plan});

void main() {
  late List<String?> contexts;
  late List<int> statuses;
  late HttpServer server;

  setUp(() async {
    contexts = [];
    statuses = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      final context = request.headers.value('x-featurehub');
      contexts.add(context);
      request.response.statusCode = statuses.isEmpty
          ? 200
          : statuses.removeAt(0);
      request.response.write(
        jsonEncode([
          {
            'id': 'env',
            'features': [
              {
                'id': '1',
                'key': 'tofu',
                'version': 1,
                'type': 'STRING',
                'value':
                    '${RegExp('plan=([a-z]*)').firstMatch('$context')?[1]}',
              },
            ],
          },
        ]),
      );
      request.response.close();
    });
  });

  for (final status in [403, 236]) {
    for (final changed in [false, true]) {
      for (final fails in [false, true]) {
        test('stopped by a $status, it is ready again with another connection'
            '${changed ? ', for a plan changed since' : ''}'
            '${fails ? ', unless that is rejected' : ''}', () async {
          const interval = Duration(minutes: 1);
          FeatureHubConnection connect([FeatureHubProvider? provider]) =>
              FeatureHubConnection(
                host: 'http://127.0.0.1:${server.port}',
                apiKey: 'default/env/key',
                repository: provider?.repository,
                mode: FeatureHubUpdateMode.passivePolling,
                pollInterval: interval,
              );
          final provider = FeatureHubProvider(
            host: 'http://127.0.0.1:${server.port}',
            apiKey: 'default/env/key',
            mode: FeatureHubUpdateMode.passivePolling,
            pollInterval: interval,
            connectionFactory: (_) => connect(),
          );
          addTearDown(provider.shutdownProvider);
          final events = <Object>[];
          provider.providerEvents.listen((e) => events.add(e.type));
          Future<Object?> read(String plan) async {
            final result = await provider.getStringFlag(
              'tofu',
              'uni',
              context: {'targetingKey': 'ling', 'plan': plan},
            );
            return result.errorCode ?? result.value;
          }

          if (status == 236) statuses = [236];
          await provider.initializeProvider(_plan('free'));
          if (status == 403) {
            // (a request of its own is rejected)
            provider.repository!.notify(SSEResultState.failure, null);
          }
          await pumpEventQueue();
          expect(events.last, ProviderLifecycleEventType.PROVIDER_STALE);
          expect(await read('free'), 'free');
          if (changed) {
            expect(await read('paid'), ErrorCode.PROVIDER_NOT_READY);
          }
          expect(contexts, hasLength(1));
          events.clear();

          if (fails) statuses = [403];
          final plan = changed ? 'paid' : 'free';
          final second = connect(provider);
          // (the features held are the user's own, unless the plan changed)
          if (!changed) expect(await read('free'), 'free');
          await second.startAndWait(_wait);
          await pumpEventQueue();
          expect(contexts.skip(1), ['plan=$plan,userkey=ling']);
          if (fails) {
            expect(provider.repository!.readyness, Readyness.Stale);
            expect(
              events,
              isNot(contains(ProviderLifecycleEventType.PROVIDER_READY)),
            );
            expect(
              await read(plan),
              changed ? ErrorCode.PROVIDER_NOT_READY : 'free',
            );
            expect(contexts, hasLength(2));
            return;
          }
          expect(
            events.where((e) => e == ProviderLifecycleEventType.PROVIDER_READY),
            hasLength(1),
          );
          expect(
            events,
            isNot(contains(ProviderLifecycleEventType.PROVIDER_STALE)),
          );
          expect(await read(plan), plan);

          expect(await read('gold'), 'gold');
          expect(contexts.skip(2), ['plan=gold,userkey=ling']);

          // and stale again if that one stops too
          events.clear();
          provider.repository!.markEnvironmentStale();
          await pumpEventQueue();
          expect(events, [ProviderLifecycleEventType.PROVIDER_STALE]);
          expect(await read('gold'), 'gold');
        });
      }
    }
  }
}
