// While a changed context's full set is awaited, a single feature or a delete
// changes nothing (featurehub-protocol.yaml repository.update_rule_new_context
// until_then; conformance new-context-single-update).
import 'dart:async';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

Map<String, Object?> _feature(String id, String key, int version, String v) => {
  'id': id,
  'key': key,
  'version': version,
  'type': 'STRING',
  'value': v,
};

void main() {
  late ClientFeatureRepository repo;
  late List<String> told;
  late int raw;

  Future<void> hold(List<Map<String, Object?>> features, bool caught) async {
    repo = ClientFeatureRepository();
    addTearDown(repo.shutdown);
    repo.notify(SSEResultState.features, features);
    repo.catchAndReleaseMode = caught;
    await pumpEventQueue();
    told = [];
    raw = 0;
    final tracker = ProviderStateTracker(
      repo,
      onStale: (_) {},
      onFlagsChanged: (keys) => told.add('changed $keys'),
    );
    addTearDown(tracker.cancel);
    for (final key in ['chago', 'tofu', 'juad']) {
      repo
          .feature(key)
          .featureUpdateStream
          .skip(1)
          .listen((_) => told.add('feature $key'));
    }
    repo.newFeatureStateAvailableStream.listen((_) => told.add('available'));
    repo.rawFeatureUpdates.listen((_) => raw++);
    await pumpEventQueue();
    told.clear();
  }

  final basic = [
    _feature('1', 'chago', 1, 'on the basic plan'),
    _feature('2', 'tofu', 1, 'on the basic plan'),
  ];
  List<String?> values() => [
    for (final key in ['chago', 'tofu', 'juad']) repo.getString(key),
  ];
  const held = ['on the basic plan', 'on the basic plan', null];

  for (final source in [featureHubEdgeSource, 'a-store']) {
    for (final caught in [false, true]) {
      final how = '(from $source${caught ? ', catch and release' : ''})';

      Future<void> updates() async {
        repo
          ..contextChanging()
          ..notify(
            SSEResultState.feature,
            _feature('1', 'chago', 9, 'on the premium plan'),
            source: source,
          )
          ..notify(
            SSEResultState.feature,
            _feature('3', 'juad', 9, 'on the premium plan'),
            source: source,
          )
          ..notify(SSEResultState.deleteFeature, {
            'id': '2',
            'key': 'tofu',
          }, source: source);
        await pumpEventQueue();
      }

      test('updates before the new full set change nothing, also once the '
          'source has stopped $how', () async {
        await hold(basic, caught);
        await updates();
        expect(values(), held);
        expect(told, isEmpty);
        expect(raw, 3, reason: 'raw listeners are told');

        repo.notify(SSEResultState.failure, null);
        await repo.release();
        await pumpEventQueue();
        expect(values(), held);
        expect(told, isEmpty);
      });

      test('the new full set replaces everything, and later updates are '
          'applied $how', () async {
        await hold(basic, caught);
        await updates();
        repo.notify(SSEResultState.features, [
          _feature('1', 'chago', 2, 'on the premium plan'),
        ], source: source);
        expect(values(), ['on the premium plan', null, null]);
        repo.notify(
          SSEResultState.feature,
          _feature('1', 'chago', 3, 'newer'),
          source: source,
        );
        await repo.release();
        expect(values(), ['newer', null, null]);
      });

      test('an empty set held stays empty $how', () async {
        await hold([], caught);
        await updates();
        await repo.release();
        await pumpEventQueue();
        expect(values(), [null, null, null]);
        expect(told, isEmpty);
      });
    }
  }
}
