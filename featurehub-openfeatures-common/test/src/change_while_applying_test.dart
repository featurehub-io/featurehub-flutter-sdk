// The one user's context changing from a listener told of a full set: that set
// is still the earlier context's, and the new one's is waited for
// (featurehub-protocol.yaml repository.update_rule_new_context
// changed_by_a_listener; conformance context-changed-by-a-listener).
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

class _Transport implements FeatureHubTransport {
  // (not a count: Dart 3.12's JavaScript compiler takes it to stay 0)
  final asked = <void>[];

  @override
  Future<void> start() async {}

  @override
  Future<void> contextChanged() async {
    asked.add(null);
  }

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}

List<Map<String, Object?>> _tofu(int version, String value) => [
  {
    'id': '1',
    'key': 'tofu',
    'version': version,
    'type': 'STRING',
    'value': value,
  },
];

MappedContext _plan(String plan) =>
    mapEvaluationContext({'targetingKey': 'ling', 'plan': plan});

void main() {
  const wait = Duration(seconds: 5);

  for (final (name, listen)
      in <(String, Stream<Object?> Function(ClientFeatureRepository))>[
        ('the feature', (repo) => repo.feature('tofu').featureUpdateStream),
        ('changed features', (repo) => repo.featuresChangedStream),
        ('new features', (repo) => repo.newFeatureStateAvailableStream),
        (
          'readiness',
          (repo) => repo.readynessStream.where((r) => r == Readyness.Ready),
        ),
        ('raw updates', (repo) => repo.rawFeatureUpdates),
      ]) {
    test('a listener to $name changes the context', () async {
      final repo = ClientFeatureRepository();
      final transport = _Transport();
      final connection = FeatureHubConnection(
        host: 'http://edge.example.com',
        apiKey: 'default/env/key',
        repository: repo,
        transport: transport,
      );
      addTearDown(repo.shutdown);
      addTearDown(connection.close);
      await connection.start(context: _plan('basic'));
      // (new features are only announced after the first)
      repo.notify(SSEResultState.features, _tofu(1, 'plain'));
      await pumpEventQueue();
      final before = connection.setContext(_plan('standard'), wait);

      Future<Readyness>? changed;
      final sub = listen(repo).listen((_) {
        if (repo.getString('tofu') == 'fried') {
          changed ??= connection.setContext(_plan('premium'), wait);
        }
      });
      addTearDown(sub.cancel);
      await pumpEventQueue();
      repo.notify(SSEResultState.features, _tofu(1, 'fried'));
      await before;
      await pumpEventQueue();

      expect(changed, isNotNull);
      expect(connection.contextChangePending, true);
      expect(repo.readyness, Readyness.Stale);
      expect(transport.asked, hasLength(2));
      var arrived = false;
      changed!.then((_) => arrived = true);
      await pumpEventQueue();
      expect(
        arrived,
        false,
        reason: "the earlier plan's are not the new one's",
      );

      // whatever its versions
      repo.notify(SSEResultState.features, _tofu(0, 'mapo'));
      expect(await changed, Readyness.Ready);
      expect(repo.getString('tofu'), 'mapo');
      expect(connection.contextChangePending, false);
    });
  }
}
