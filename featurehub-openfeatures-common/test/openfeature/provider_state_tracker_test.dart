import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

final _pastry = FeatureState(
  id: 'fv-pastry',
  key: 'kwong-pastry',
  version: 1,
  type: FeatureValueType.STRING,
  value: 'mango',
);

Future<void> _pump() => Future<void>.delayed(Duration.zero);

void main() {
  late ClientFeatureRepository repo;
  late List<String> events;
  ProviderStateTracker? tracker;

  ProviderStateTracker track() => tracker = ProviderStateTracker(
    repo,
    onStale: (cause) => events.add('stale ${cause.name}'),
    onFlagsChanged: (keys) => events.add('changed $keys'),
  );

  setUp(() {
    repo = ClientFeatureRepository()
      ..notify(SSEResultState.features, [_pastry]);
    events = [];
  });

  tearDown(() async {
    await tracker?.cancel();
    repo.shutdown();
  });

  test('a lost connection (bye) is not stale', () async {
    track();
    repo.notify(SSEResultState.bye, null);
    await _pump();
    repo.notify(SSEResultState.features, [_pastry]);
    await _pump();
    expect(events, isEmpty);
    expect(tracker!.stale, false);
  });

  test('a stale environment is stale once, and the features stay', () async {
    track();
    repo.markEnvironmentStale();
    repo.markEnvironmentStale();
    await _pump();

    expect(events, ['stale environmentStale']);
    expect(tracker!.stale, true);
    expect(repo.readyness, Readyness.Stale);
    expect(repo.evaluate('kwong-pastry').value, 'mango');
  });

  for (final (name, change) in <(String, void Function())>[
    ('a stale environment', () => repo.markEnvironmentStale()),
    ('a failure', () => repo.notify(SSEResultState.failure, null)),
    ('a change', () => repo.notify(SSEResultState.features, <FeatureState>[])),
  ]) {
    // a provider initialized again does not wait for the earlier tracker
    test('$name just before cancelling is not reported after it', () async {
      final cancelled = track();
      await _pump();
      change();
      cancelled.cancel();
      await _pump();
      expect(events, isEmpty);
    });
  }

  test('a failure after features is stale, and the features stay', () async {
    track();
    repo.notify(SSEResultState.failure, null);
    await _pump();

    expect(events, ['stale connectionFailed']);
    expect(tracker!.stale, true);
    expect(repo.evaluate('kwong-pastry').value, 'mango');
  });

  test('stale is reported once, whatever comes after', () async {
    track();
    repo.markEnvironmentStale();
    await _pump();
    repo.notify(SSEResultState.failure, null);
    repo.notify(SSEResultState.features, [_pastry]);
    await _pump();
    expect(events, ['stale environmentStale']);
  });

  test('a source already stopped is reported after creation', () async {
    repo.markEnvironmentStale();
    track();
    expect(events, isEmpty, reason: 'after the provider reports ready');
    await _pump();
    expect(events, ['stale environmentStale']);
  });

  group('a flag that changes without a new version', () {
    FeatureState pastry({String value = 'mango', String? v, bool? l}) =>
        _pastry.copyWith(value: value, v: v, l: l);

    for (final (name, changed) in [
      ('value', pastry(value: 'durian')),
      ('strategy', pastry(v: 'by-date')),
    ]) {
      test('is reported: $name', () async {
        track();
        repo.notify(SSEResultState.features, [changed]);
        await _pump();
        expect(events, ['changed [kwong-pastry]']);
        repo.notify(SSEResultState.features, [changed]);
        await _pump();
        expect(events, hasLength(1));
      });
    }

    // conformance: value-changes-without-version
    test('is reported once: a value and a lock', () async {
      FeatureState chago({bool locked = false}) => FeatureState(
        id: 'fv-chago',
        key: 'chago',
        version: 1,
        l: locked,
        type: FeatureValueType.BOOLEAN,
        value: true,
      );
      repo.notify(SSEResultState.features, [_pastry, chago()]);
      await _pump();
      track();
      final changed = [pastry(value: 'durian'), chago(locked: true)];
      repo.notify(SSEResultState.features, changed);
      await _pump();
      expect(events, ['changed [kwong-pastry, chago]']);
      repo.notify(SSEResultState.features, changed);
      await _pump();
      expect(events, hasLength(1));
    });

    test('is not for a new context, but is after it', () async {
      track();
      repo.contextChanging();
      repo.notify(SSEResultState.features, [pastry(value: 'durian')]);
      await _pump();
      expect(events, isEmpty);
      repo.notify(SSEResultState.features, [pastry(value: 'tofu')]);
      await _pump();
      expect(events, ['changed [kwong-pastry]']);
    });
  });
}
