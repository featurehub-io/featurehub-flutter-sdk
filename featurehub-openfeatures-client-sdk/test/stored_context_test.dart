// The one user's own plan changes while the stores are attaching: the features
// a store has loaded are for the plan before it, and are never the new one's
// (feature-store.yaml local_storage_store.context_changed_while_attaching;
// conformance local-storage-context-changed-while-attaching).
import 'dart:async';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_client_sdk/featurehub_openfeatures_client_sdk.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    as fh;
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';
import 'package:test/test.dart';

FeatureState _tofu(String value) => FeatureState(
  id: '1',
  key: 'tofu',
  version: 1,
  type: FeatureValueType.STRING,
  value: value,
);

/// Loads the features stored for the context it is attached with, and then
/// takes until [finish] to attach.
class _SlowStore implements fh.FeatureStore {
  final finish = Completer<void>();

  @override
  bool get connected => true;

  @override
  Future<void> attach(fh.FeatureStoreTarget target) async {
    target.repository.notify(SSEResultState.features, [
      _tofu('stored for the basic plan'),
    ], source: 'slow-store');
    await finish.future;
  }

  @override
  Future<void> close() async {}
}

/// Answers when the test does.
class _Transport implements fh.FeatureHubTransport {
  final fh.ClientFeatureRepository repository;
  var starts = 0;
  var contexts = 0;

  _Transport(this.repository);

  @override
  Future<void> start() async => starts++;

  @override
  Future<void> contextChanged() async => contexts++;

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}

EvaluationContext _plan(String plan) =>
    EvaluationContext(targetingKey: 'ling', attributes: {'plan': plan});

void main() {
  late _SlowStore store;
  late _Transport transport;
  late FeatureHubProvider provider;
  late List<ProviderEventType> events;

  setUp(() {
    store = _SlowStore();
    provider = FeatureHubProvider(
      host: 'http://edge.example.com',
      apiKey: 'default/env/key',
      stores: [store],
      transportFactory: (target) => transport = _Transport(target.repository),
      waitForReady: const Duration(milliseconds: 200),
    );
    events = [];
    provider.events.listen((e) => events.add(e.type));
  });

  tearDown(() => provider.shutdown());

  ResolutionDetails<String> resolve(EvaluationContext context) =>
      provider.resolveStringValue('tofu', 'the default', context);

  test('the stored features of the plan before are not resolved for the new '
      'one', () async {
    final initialized = provider.initialize(_plan('basic'));
    await pumpEventQueue();
    final changed = provider.onContextChanged(_plan('basic'), _plan('premium'));
    store.finish.complete();
    await pumpEventQueue();
    expect(events, isNot(contains(ProviderEventType.ready)));
    expect(resolve(_plan('premium')).value, 'the default');

    transport.repository.notify(SSEResultState.features, [_tofu('premium')]);
    await initialized;
    await changed;
    await pumpEventQueue();
    expect(events, contains(ProviderEventType.ready));
    expect(resolve(_plan('premium')).value, 'premium');
    expect(transport.starts, 1);
    expect(transport.contexts, 0, reason: 'starting asked for them');
  });

  test('nor once FeatureHub has not answered in time', () async {
    final initialized = provider.initialize(_plan('basic'));
    await pumpEventQueue();
    final changed = provider.onContextChanged(_plan('basic'), _plan('premium'));
    store.finish.complete();
    await initialized;
    await changed;
    await pumpEventQueue();
    expect(events, isNot(contains(ProviderEventType.ready)));
    expect(events, contains(ProviderEventType.error));
    expect(resolve(_plan('premium')).value, 'the default');

    // late, but still theirs
    transport.repository.notify(SSEResultState.features, [_tofu('premium')]);
    await pumpEventQueue();
    expect(events, contains(ProviderEventType.ready));
    expect(resolve(_plan('premium')).value, 'premium');
  });

  test('changed back to the plan they are for, they are resolved', () async {
    final initialized = provider.initialize(_plan('basic'));
    await pumpEventQueue();
    provider.onContextChanged(_plan('basic'), _plan('premium')).ignore();
    provider.onContextChanged(_plan('premium'), _plan('basic')).ignore();
    store.finish.complete();
    await initialized;
    await pumpEventQueue();
    expect(events, contains(ProviderEventType.ready));
    expect(resolve(_plan('basic')).value, 'stored for the basic plan');
  });
}
