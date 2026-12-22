// The repository's rules for features made again, held-back updates and
// listeners (featurehub-protocol.yaml 1.6.0 repository), and strategies of an
// unknown type (rollout-strategies.yaml 2.1.0 matchers.unknown).
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

FeatureState _feature(
  String id,
  int version,
  String value, {
  String key = 'ling-orm',
  bool locked = false,
}) => FeatureState(
  id: id,
  key: key,
  version: version,
  l: locked,
  type: FeatureValueType.STRING,
  value: value,
);

void main() {
  late ClientFeatureRepository repo;

  setUp(() => repo = ClientFeatureRepository());
  tearDown(() => repo.shutdown());

  void full(List<FeatureState> features, {String? source}) => source == null
      ? repo.notify(SSEResultState.features, features)
      : repo.notify(SSEResultState.features, features, source: source);

  group('a feature deleted and made again (another id, a low version)', () {
    setUp(() => full([_feature('1', 7, 'old')]));

    test('is replaced by a full set from the source', () {
      full([_feature('2', 1, 'new')]);
      expect(repo.getString('ling-orm'), 'new');
      // and then follows its own versions
      full([_feature('2', 0, 'older')]);
      expect(repo.getString('ling-orm'), 'new');
    });

    test('is not by a single feature, nor by a store', () {
      repo.notify(SSEResultState.feature, _feature('2', 1, 'new'));
      expect(repo.getString('ling-orm'), 'old');
      full([_feature('2', 1, 'new')], source: 'redis-store');
      expect(repo.getString('ling-orm'), 'old');
    });

    test('the same feature with a lower version is still rejected', () {
      full([_feature('1', 6, 'older')]);
      expect(repo.getString('ling-orm'), 'old');
    });

    test('is replaced on release, when held back', () async {
      repo.catchAndReleaseMode = true;
      full([_feature('1', 8, 'held')]);
      full([_feature('2', 1, 'new')]);
      expect(repo.getString('ling-orm'), 'old');
      await repo.release();
      expect(repo.getString('ling-orm'), 'new');
    });

    test('a held single feature does not replace it on release', () async {
      repo.catchAndReleaseMode = true;
      repo.notify(SSEResultState.feature, _feature('2', 1, 'new'));
      await repo.release();
      expect(repo.getString('ling-orm'), 'old');
    });
  });

  group('a late deletion of the feature that had its key before', () {
    setUp(() => full([_feature('old', 7, 'ling')]));

    void delete(Map<String, dynamic> feature) =>
        repo.notify(SSEResultState.deleteFeature, feature);

    test('does not remove the one made again', () {
      full([_feature('new', 1, 'orm')]);
      delete({'key': 'ling-orm', 'id': 'old'});
      expect(repo.getString('ling-orm'), 'orm');
      delete({'key': 'ling-orm', 'id': 'new'});
      expect(repo.exists('ling-orm'), false);
    });

    test('with no id, removes the one with the key', () {
      delete({'key': 'ling-orm'});
      expect(repo.exists('ling-orm'), false);
    });

    test('if either has no id, removes the one with the key', () {
      delete({'key': 'ling-orm', 'id': ''});
      expect(repo.exists('ling-orm'), false);
      full([_feature('', 1, 'orm')]);
      delete({'key': 'ling-orm', 'id': 'old'});
      expect(repo.exists('ling-orm'), false);
    });

    test('does not remove the one made again, held back', () async {
      repo.catchAndReleaseMode = true;
      full([_feature('new', 1, 'orm')]);
      delete({'key': 'ling-orm', 'id': 'old'});
      expect(repo.exists('ling-orm'), false);
      await repo.release();
      expect(repo.getString('ling-orm'), 'orm');
    });

    test('of one held back discards it', () async {
      repo.catchAndReleaseMode = true;
      full([_feature('new', 1, 'orm')]);
      delete({'key': 'ling-orm', 'id': 'new'});
      expect(repo.getString('ling-orm'), 'ling');
      await repo.release();
      expect(repo.exists('ling-orm'), false);
    });
  });

  group('a key twice in one full set, with different ids', () {
    for (final caught in [false, true]) {
      test('the highest version, then the last, from the source'
          '${caught ? ' (held back)' : ''}', () async {
        full([_feature('0', 1, 'first')]);
        repo.catchAndReleaseMode = caught;
        for (final (features, value) in [
          ([_feature('1', 3, 'ling'), _feature('2', 2, 'orm')], 'ling'),
          ([_feature('1', 3, 'ling'), _feature('2', 3, 'orm')], 'orm'),
        ]) {
          var changes = 0;
          final sub = repo.featuresChangedStream.listen((_) => changes++);
          full(features);
          await repo.release();
          await pumpEventQueue();
          expect(repo.getString('ling-orm'), value);
          expect(changes, 1);
          // the next poll changes nothing
          full(features);
          await repo.release();
          await pumpEventQueue();
          expect(changes, 1);
          await sub.cancel();
        }
      });
    }

    test('the last, from a shared store', () {
      repo.notify(
        SSEResultState.features,
        [_feature('1', 3, 'ling'), _feature('2', 1, 'orm')],
        source: 'redis-store',
        replace: true,
      );
      expect(repo.getString('ling-orm'), 'orm');
    });
  });

  group("a context change's features, with catch and release", () {
    setUp(() {
      repo.catchAndReleaseMode = true;
      full([_feature('1', 1, 'ling'), _feature('c', 1, 'dog', key: 'chago')]);
    });

    test('are applied at once, and discard what was held back', () async {
      var changes = 0;
      repo.featuresChangedStream.listen((_) => changes++);
      // held for ling, chago removed
      full([_feature('1', 2, 'ling')]);
      expect(repo.exists('chago'), true);

      repo.contextChanging();
      full([_feature('1', 2, 'orm'), _feature('c', 1, 'cat', key: 'chago')]);
      expect(repo.readyness, Readyness.Ready);
      expect(repo.getString('ling-orm'), 'orm');
      expect(repo.getString('chago'), 'cat');
      await pumpEventQueue();
      expect(changes, 1);

      await repo.release();
      expect(repo.getString('ling-orm'), 'orm');
      expect(repo.getString('chago'), 'cat');
    });

    test("a store's features are the new context's too, and the source's "
        'first ones after them are applied at once', () async {
      var changes = 0;
      repo.featuresChangedStream.listen((_) => changes++);
      // held for ling, chago removed
      full([_feature('1', 2, 'ling')]);

      repo.contextChanging();
      full([
        _feature('1', 2, 'stored'),
        _feature('c', 1, 'dog', key: 'chago'),
      ], source: 'local-store');
      expect(repo.readyness, Readyness.Ready);
      expect(repo.getString('ling-orm'), 'stored');
      await repo.release();
      expect(repo.getString('ling-orm'), 'stored');
      expect(repo.exists('chago'), true);
      await pumpEventQueue();
      expect(changes, 1);

      full([_feature('1', 2, 'orm'), _feature('c', 1, 'dog', key: 'chago')]);
      expect(repo.getString('ling-orm'), 'orm');
      await pumpEventQueue();
      expect(changes, 2);

      // and then updates are held back again
      full([_feature('1', 3, 'orm3')]);
      expect(repo.getString('ling-orm'), 'orm');
      expect(repo.exists('chago'), true);
      await repo.release();
      expect(repo.getString('ling-orm'), 'orm3');
      expect(repo.exists('chago'), false);
    });

    test('later updates are held back again', () async {
      repo.contextChanging();
      full([_feature('1', 1, 'orm')]);
      full([_feature('1', 2, 'orm2')]);
      expect(repo.getString('ling-orm'), 'orm');
      await repo.release();
      expect(repo.getString('ling-orm'), 'orm2');
    });
  });

  test('a different lock at the same version is applied', () async {
    var changes = 0;
    repo.featuresChangedStream.listen((_) => changes++);
    full([_feature('1', 1, 'ling')]);
    await pumpEventQueue();
    changes = 0;
    full([_feature('1', 1, 'ling', locked: true)]);
    expect(repo.featureStates.single.l, true);
    repo.notify(SSEResultState.feature, _feature('1', 1, 'ling'));
    expect(repo.featureStates.single.l, false);
    full([_feature('1', 1, 'ling')]);
    await pumpEventQueue();
    expect(changes, 2);
  });

  test("a feature's listeners are told when its lock changes", () async {
    full([_feature('1', 1, 'ling')]);
    var told = 0;
    repo.feature('ling-orm').featureUpdateStream.listen((_) => told++);
    await pumpEventQueue();
    told = 0;
    full([_feature('1', 2, 'ling', locked: true)]);
    await pumpEventQueue();
    expect(told, 1);
    full([_feature('1', 3, 'ling', locked: true)]);
    await pumpEventQueue();
    expect(told, 1, reason: 'nothing a listener can see has changed');
    full([_feature('1', 4, 'ling')]);
    await pumpEventQueue();
    expect(told, 2);
  });

  group('a strategy attribute that this SDK does not know', () {
    Map<String, dynamic> pastry(Map<String, dynamic> attribute) => {
      'id': 'p',
      'key': 'kwong-pastry',
      'version': 1,
      'type': 'STRING',
      'value': 'mango',
      'strategies': [
        {
          'id': 'unknown',
          'value': 'durian',
          'attributes': [attribute],
        },
        {
          'id': 'known',
          'value': 'tofu',
          'attributes': [
            {
              'conditional': 'EQUALS',
              'type': 'STRING',
              'fieldName': 'name',
              'values': ['juad'],
            },
          ],
        },
      ],
    };

    for (final (name, attribute) in [
      (
        'a new type',
        {
          'conditional': 'EQUALS',
          'type': 'COLOUR',
          'fieldName': 'shop',
          'values': ['omu&co'],
          'shade': 'dark',
        },
      ),
      (
        'no type',
        {
          'conditional': 'NOT_EQUALS',
          'fieldName': 'shop',
          'values': ['x'],
        },
      ),
      (
        'a new conditional',
        {
          'conditional': 'RHYMES_WITH',
          'type': 'STRING',
          'fieldName': 'shop',
          'values': ['omu&co'],
        },
      ),
    ]) {
      test('$name never matches, and the rest of the feature works', () {
        String? valueFor(String name) =>
            '${repo.evaluate('kwong-pastry', context: MapStrategyContext({'shop': 'omu&co', 'name': name})).value}';

        final json = pastry(attribute);
        repo.notify(SSEResultState.features, [json]);
        expect(valueFor('juad'), 'tofu');
        expect(valueFor('uni'), 'mango');

        // passed on as it came: another SDK may know it
        final held = repo.featureStates.single;
        for (final f in [held, held.copyWith()]) {
          final strategies = f.toJson()['strategies'] as List;
          expect(
            ((strategies.first as Map)['attributes'] as List).single,
            attribute,
          );
        }
        final snapshot = FeatureSnapshot.from({
          'features': [json],
        });
        expect(snapshot.features.single, held);
      });
    }
  });
}
