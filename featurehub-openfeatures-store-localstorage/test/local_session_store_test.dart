import 'dart:async';
import 'dart:convert';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_store_localstorage/featurehub_openfeatures_store_localstorage.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

class _MemoryStorage implements FeatureStorage {
  final items = <String, String>{};
  @override
  String? getItem(String key) => items[key];
  @override
  void setItem(String key, String value) => items[key] = value;
}

FeatureState _feature(String id, int version, {String? key, Object? value}) =>
    FeatureState(
      id: id,
      key: key ?? 'key-$id',
      version: version,
      type: FeatureValueType.STRING,
      value: value ?? 'v$version',
    );

const _host = 'http://edge.example.com';
const _apiKey = 'default/env/key*secret';
const _storageKey = '$_host/features/$_apiKey';

Future<void> _pump() => Future<void>.delayed(Duration.zero);

void main() {
  late ClientFeatureRepository repo;
  late _MemoryStorage storage;
  late LocalSessionStore store;

  FeatureStoreTarget target() =>
      FeatureStoreTarget(repository: repo, host: _host, apiKey: _apiKey);

  Map<String, dynamic> stored() =>
      jsonDecode(storage.items[_storageKey]!) as Map<String, dynamic>;

  setUp(() {
    repo = ClientFeatureRepository();
    storage = _MemoryStorage();
    store = LocalSessionStore(storage: storage);
  });

  tearDown(() async {
    await store.close();
    repo.shutdown();
  });

  group('attaching', () {
    test('follows the repository', () async {
      expect(store.connected, false);
      await store.attach(target());
      expect(store.connected, true);
    });

    test('does nothing when storage is empty', () async {
      await store.attach(target());
      expect(repo.readyness, Readyness.NotReady);
      expect(storage.items, isEmpty);
    });

    test('loads the stored features into the repository', () async {
      storage.items[_storageKey] = jsonEncode({
        'a': _feature('a', 3, key: 'colour', value: 'green').toJson(),
      });
      await store.attach(target());

      expect(repo.readyness, Readyness.Ready);
      expect(repo.evaluate('colour').value, 'green');
      // loading them does not write them back
      await _pump();
      expect(stored().keys, ['a']);
    });

    test('ignores malformed data', () async {
      storage.items[_storageKey] = '{not json';
      await store.attach(target());
      expect(repo.readyness, Readyness.NotReady);
    });

    // conformance: store-nothing-valid
    test('ignores a set with nothing valid in it', () async {
      storage.items[_storageKey] = '{"a":{}}';
      await store.attach(target());
      expect(repo.readyness, Readyness.NotReady);
    });

    test('an empty set is a set', () async {
      storage.items[_storageKey] = '{}';
      await store.attach(target());
      expect(repo.readyness, Readyness.Ready);
    });

    test('skips what is not valid beside features that are', () async {
      storage.items[_storageKey] = jsonEncode({
        'a': <String, Object?>{},
        'b': null,
        'c': _feature('c', 3, key: 'tofu', value: 'char-siu').toJson(),
      });
      await store.attach(target());
      expect(repo.evaluate('tofu').value, 'char-siu');
      expect(repo.featureStates, hasLength(1));
    });

    test('keeps environments apart', () async {
      storage.items['$_host/features/other/env/key*x'] = jsonEncode({
        'a': _feature('a', 1).toJson(),
      });
      await store.attach(target());
      expect(repo.readyness, Readyness.NotReady);
    });
  });

  // conformance: store-refused-stays-open
  test('refuses a second repository until it is closed', () async {
    await store.attach(target());
    final other = ClientFeatureRepository();
    addTearDown(other.shutdown);
    final second = FeatureStoreTarget(
      repository: other,
      host: _host,
      apiKey: 'default/other/key*x',
    );
    await expectLater(store.attach(second), throwsStateError);
    repo.notify(SSEResultState.features, [_feature('a', 1)]);
    await _pump();
    expect(stored().keys, ['a']);
    await store.close();
    await store.attach(second);
    expect(store.connected, true);
  });

  group('updates', () {
    setUp(() => store.attach(target()));

    test('a full set replaces the stored features', () async {
      repo.notify(SSEResultState.features, [
        _feature('a', 1),
        _feature('b', 1),
      ]);
      await _pump();
      expect(stored().keys, unorderedEquals(['a', 'b']));

      repo.notify(SSEResultState.features, [_feature('c', 1)]);
      await _pump();
      expect(stored().keys, ['c']);
    });

    test('a single feature is added or replaced', () async {
      repo.notify(SSEResultState.features, [_feature('a', 1)]);
      repo.notify(SSEResultState.feature, _feature('b', 1).toJson());
      repo.notify(SSEResultState.feature, _feature('a', 2).toJson());
      await _pump();

      expect(stored().keys, unorderedEquals(['a', 'b']));
      expect(stored()['a']['version'], 2);
    });

    // conformance: local-storage-no-lone-feature
    test('nothing is stored until there is a full set', () async {
      repo.notify(SSEResultState.feature, _feature('a', 1).toJson());
      repo.notify(SSEResultState.deleteFeature, {'id': 'b', 'key': 'key-b'});
      await _pump();
      expect(storage.items, isEmpty);

      repo.notify(SSEResultState.features, [
        _feature('a', 1),
        _feature('b', 1),
      ]);
      await _pump();
      expect(stored().keys, unorderedEquals(['a', 'b']));
    });

    test('a single feature is added to a stored set', () async {
      await store.close();
      storage.items[_storageKey] = jsonEncode({'a': _feature('a', 1).toJson()});
      await store.attach(target());
      repo.notify(SSEResultState.feature, _feature('b', 1).toJson());
      await _pump();
      expect(stored().keys, unorderedEquals(['a', 'b']));
    });

    test('a deleted feature is removed', () async {
      repo.notify(SSEResultState.features, [
        _feature('a', 1),
        _feature('b', 1),
      ]);
      repo.notify(SSEResultState.deleteFeature, _feature('a', 1).toJson());
      await _pump();
      expect(stored().keys, ['b']);
    });

    test('a renamed feature is kept once, and deleted by its id', () async {
      repo.notify(SSEResultState.features, [_feature('a', 1, key: 'fiona')]);
      repo.notify(
        SSEResultState.feature,
        _feature('a', 1, key: 'chago').toJson(),
      );
      await _pump();
      expect(stored()['a']['key'], 'chago');
      repo.notify(SSEResultState.deleteFeature, {'id': 'a', 'key': 'fiona'});
      await _pump();
      expect(stored(), isEmpty);
    });

    test('a late delete leaves a feature made again with the key', () async {
      repo.notify(SSEResultState.features, [_feature('b', 1, key: 'tofu')]);
      repo.notify(SSEResultState.deleteFeature, {'id': 'a', 'key': 'tofu'});
      await _pump();
      expect(stored().keys, ['b']);
      repo.notify(SSEResultState.deleteFeature, {'key': 'tofu'});
      await _pump();
      expect(stored(), isEmpty);
    });

    test('its own updates are ignored', () async {
      repo.notify(SSEResultState.features, [
        _feature('a', 1),
      ], source: localSessionStoreSource);
      await _pump();
      expect(storage.items, isEmpty);
    });

    test('nothing is stored after closing', () async {
      await store.close();
      repo.notify(SSEResultState.features, [_feature('a', 1)]);
      await _pump();
      expect(storage.items, isEmpty);
    });
  });

  group('a server-evaluated key', () {
    const serverKey = 'default/env/key';
    FeatureStoreTarget contextTarget(
      ClientFeatureRepository repository,
      String user, {
      String plan = 'basic',
    }) {
      final context = mapEvaluationContext({
        'targetingKey': user,
        'plan': plan,
      });
      return FeatureStoreTarget(
        repository: repository,
        host: _host,
        apiKey: serverKey,
        sendsContext: true,
        contextHeader: context.header,
      );
    }

    /// Starts [repository] for [user], as the connection does after the
    /// stores attach.
    void startFor(
      ClientFeatureRepository repository,
      String user, {
      String plan = 'basic',
    }) {
      mapEvaluationContext({
        'targetingKey': user,
        'plan': plan,
      }).applyTo(repository.clientContext);
      repository.clientContext.build();
    }

    test('loads only the features stored for its own context', () async {
      await store.attach(contextTarget(repo, 'ling'));
      startFor(repo, 'ling');
      repo.notify(SSEResultState.features, [
        _feature('a', 1, key: 'colour', value: 'chago'),
      ]);
      await _pump();
      await store.close();

      // another user starts: the features stored for ling are not theirs
      final orm = ClientFeatureRepository();
      final ormStore = LocalSessionStore(storage: storage);
      await ormStore.attach(contextTarget(orm, 'orm'));
      expect(orm.readyness, Readyness.NotReady);
      expect(orm.evaluate('colour').exists, false);
      await ormStore.close();
      orm.shutdown();

      // ling again starts with them
      final again = ClientFeatureRepository();
      final lingStore = LocalSessionStore(storage: storage);
      await lingStore.attach(contextTarget(again, 'ling'));
      expect(again.evaluate('colour').value, 'chago');
      await lingStore.close();
      again.shutdown();
    });

    test(
      'after a context change, features are stored for the new one',
      () async {
        await store.attach(contextTarget(repo, 'ling'));
        startFor(repo, 'ling');
        repo.notify(SSEResultState.features, [
          _feature('a', 1, key: 'colour', value: 'chago'),
        ]);
        await _pump();

        startFor(repo, 'ling', plan: 'premium');
        repo.notify(SSEResultState.features, [
          _feature('a', 2, key: 'colour', value: 'fiona'),
        ]);
        await _pump();
        await store.close();

        expect(storage.items, hasLength(2), reason: 'one per context');
        for (final (plan, colour) in [
          ('basic', 'chago'),
          ('premium', 'fiona'),
        ]) {
          final next = ClientFeatureRepository();
          final s = LocalSessionStore(storage: storage);
          await s.attach(contextTarget(next, 'ling', plan: plan));
          expect(next.evaluate('colour').value, colour, reason: plan);
          await s.close();
          next.shutdown();
        }
      },
    );

    /// The colours stored for each of ling's plans.
    Future<Object?> storedColour(String plan) async {
      final next = ClientFeatureRepository();
      final s = LocalSessionStore(storage: storage);
      await s.attach(contextTarget(next, 'ling', plan: plan));
      final colour = next.readyness == Readyness.NotReady
          ? 'nothing stored'
          : next.evaluate('colour').value;
      await s.close();
      next.shutdown();
      return colour;
    }

    // conformance: local-storage-late-update
    test('a set is not stored for the plan its user has changed to '
        'since', () async {
      await store.attach(contextTarget(repo, 'ling'));
      startFor(repo, 'ling');
      repo.notify(SSEResultState.features, [
        _feature('a', 1, key: 'colour', value: 'chago'),
      ]);
      // before the store has been told
      repo.contextChanging();
      startFor(repo, 'ling', plan: 'premium');
      await _pump();

      expect(await storedColour('premium'), 'nothing stored');
      expect(await storedColour('basic'), 'chago');

      repo.notify(SSEResultState.features, [
        _feature('a', 1, key: 'colour', value: 'fiona'),
      ]);
      await _pump();
      expect(await storedColour('premium'), 'fiona');
      expect(await storedColour('basic'), 'chago');
    });

    // conformance: local-storage-no-lone-feature
    test('a single update before a new plan has its full set stores '
        'nothing', () async {
      await store.attach(contextTarget(repo, 'ling'));
      startFor(repo, 'ling');
      repo.notify(SSEResultState.features, [
        _feature('a', 1, key: 'colour', value: 'chago'),
        _feature('b', 1),
      ]);
      await _pump();

      repo.contextChanging();
      startFor(repo, 'ling', plan: 'premium');
      repo
        ..notify(
          SSEResultState.feature,
          _feature('a', 2, key: 'colour', value: 'fiona').toJson(),
        )
        ..notify(SSEResultState.deleteFeature, {'id': 'b', 'key': 'key-b'});
      await _pump();
      expect(await storedColour('premium'), 'nothing stored');
      expect(await storedColour('basic'), 'chago');
    });
  });

  test('a strategy type this SDK does not know does not lose the '
      'features', () async {
    final pastry = _feature('p', 1, key: 'kwong-pastry', value: 'mango');
    storage.setItem(
      _storageKey,
      jsonEncode({
        'p': {
          ...pastry.toJson(),
          'strategies': [
            {
              'id': 's',
              'value': 'durian',
              'attributes': [
                {
                  'conditional': 'EQUALS',
                  'type': 'COLOUR',
                  'fieldName': 'shop',
                  'values': ['omu&co'],
                },
              ],
            },
          ],
        },
      }),
    );
    await store.attach(target());
    expect(repo.evaluate('kwong-pastry').value, 'mango');
  });

  group('browser storage', () {
    for (final (name, storage, make) in [
      ('sessionStorage', web.window.sessionStorage, () => LocalSessionStore()),
      (
        'localStorage',
        web.window.localStorage,
        () => LocalSessionStore.localStorage(),
      ),
    ]) {
      test('$name keeps the features for the next start', () async {
        storage.removeItem(_storageKey);

        final first = make();
        await first.attach(target());
        repo.notify(SSEResultState.features, [
          _feature('a', 7, key: 'colour', value: 'purple'),
        ]);
        await _pump();
        await first.close();
        expect(storage.getItem(_storageKey), isNotNull);

        // a new start, before FeatureHub has answered
        final next = ClientFeatureRepository();
        final second = make();
        await second.attach(
          FeatureStoreTarget(repository: next, host: _host, apiKey: _apiKey),
        );
        expect(next.evaluate('colour').value, 'purple');
        await second.close();
        next.shutdown();
        storage.removeItem(_storageKey);
      });
    }
  });
}
