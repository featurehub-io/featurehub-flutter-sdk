import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_store_redis/featurehub_openfeatures_store_redis.dart';
import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart'
    show FeatureHubProvider, featuresSha;
import 'package:logging/logging.dart';
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:test/test.dart';

/// An in-memory Redis with WATCH semantics.
class FakeRedis implements RedisCommands {
  final data = <String, String>{};
  final _versions = <String, int>{};
  var _clock = 0;
  String? _watched;
  int? _watchedVersion;
  var setAllCalls = 0;
  var getAllCalls = 0;
  var watchCalls = 0;
  var closed = false;

  /// Makes [setAll] throw, as a lost connection would.
  var failSetAll = false;

  /// Makes [watch] throw.
  var failWatch = false;

  /// Makes [get] throw.
  var failGet = false;

  /// Called with the key once [get] has read it.
  void Function(String key)? afterGet;

  Completer<void>? _held;

  /// Makes [get] wait for [release], as a slow Redis would.
  void hold() => _held = Completer();

  void release() {
    _held?.complete();
    _held = null;
  }

  bool get watching => _watched != null;

  /// Called between WATCH and EXEC, e.g. to simulate another writer.
  void Function()? beforeExec;

  @override
  Future<String?> get(String key) async {
    await _held?.future;
    if (failGet) throw StateError('connection lost');
    final value = data[key];
    afterGet?.call(key);
    return value;
  }

  @override
  Future<List<String?>> getAll(List<String> keys) async {
    getAllCalls++;
    return [for (final key in keys) await get(key)];
  }

  @override
  Future<void> set(String key, String value) async {
    data[key] = value;
    _versions[key] = ++_clock;
  }

  @override
  Future<void> watch(String key) async {
    if (failWatch) throw StateError('connection lost');
    watchCalls++;
    _watched = key;
    _watchedVersion = _versions[key];
  }

  @override
  Future<void> unwatch() async => _watched = null;

  @override
  Future<bool> setAll(Map<String, String> values) async {
    setAllCalls++;
    if (failSetAll) throw StateError('connection lost');
    beforeExec?.call();
    final watched = _watched;
    _watched = null;
    if (watched != null && _versions[watched] != _watchedVersion) {
      return false;
    }
    for (final e in values.entries) {
      await set(e.key, e.value);
    }
    return true;
  }

  @override
  Future<void> close() async => closed = true;
}

/// A connection to FeatureHub that sends [features] once.
class _FixedTransport implements FeatureHubTransport {
  final ClientFeatureRepository repository;
  final List<FeatureState> features;

  /// Whether it is rejected instead.
  final bool rejected;

  _FixedTransport(this.repository, this.features, {this.rejected = false});

  @override
  Future<void> start() async => rejected
      ? repository.notify(SSEResultState.failure, null)
      : repository.notify(SSEResultState.features, features);

  @override
  Future<void> contextChanged() async {}

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}

/// A connection to FeatureHub that never answers.
class _SilentTransport implements FeatureHubTransport {
  @override
  Future<void> start() async {}

  @override
  Future<void> contextChanged() async {}

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}

FeatureState _feature(String id, int version, {String? value, String? key}) =>
    FeatureState(
      id: id,
      key: key ?? 'key-$id',
      version: version,
      type: FeatureValueType.STRING,
      value: value ?? '$id-v$version',
    );

const _apiKey = 'default/env-1/key*secret';
const _featuresKey = 'featurehub_env-1';
const _shaKey = 'featurehub_env-1_sha';

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  late FakeRedis redis;
  late ClientFeatureRepository repo;
  late RedisFeatureStore store;

  FeatureStoreTarget target([String apiKey = _apiKey]) =>
      FeatureStoreTarget(repository: repo, host: 'http://edge', apiKey: apiKey);

  /// Writes features to Redis as another process would.
  void external(List<FeatureState> features) {
    redis.set(
      _featuresKey,
      jsonEncode(features.map((f) => f.toJson()).toList()),
    );
    redis.set(_shaKey, featuresSha(features));
  }

  List<FeatureState> stored() =>
      FeatureState.listFromJson(jsonDecode(redis.data[_featuresKey]!));

  setUp(() {
    redis = FakeRedis();
    repo = ClientFeatureRepository();
    store = RedisFeatureStore(
      redis,
      backoff: const Duration(milliseconds: 1),
      retryUpdateCount: 3,
    );
  });

  tearDown(() async {
    await store.close();
    repo.shutdown();
  });

  group('the SHA', () {
    // computed by the TypeScript SDK's store
    test('matches the other SDKs', () {
      expect(
        featuresSha([
          FeatureState(
            id: 'f3c1a2b4-1d2e-4c5b-9a8b-7c6d5e4f3a2b',
            key: 'a',
            version: 3,
            type: FeatureValueType.BOOLEAN,
          ),
          FeatureState(
            id: '0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d',
            key: 'b',
            version: 12,
            type: FeatureValueType.BOOLEAN,
          ),
          FeatureState(
            id: 'a0000000-0000-4000-8000-000000000000',
            key: 'c',
            version: 1,
            type: FeatureValueType.BOOLEAN,
          ),
        ]),
        'ffef4b48076b58be67b0abe8baa76b13915242208613701a2d3a8328e3eb4ef1',
      );
      expect(
        featuresSha([
          FeatureState(
            id: 'only',
            key: 'o',
            version: 0,
            type: FeatureValueType.BOOLEAN,
          ),
        ]),
        '03a55f20ac287349c236160cf813e321e0084e7c2cdef7cabf43374a85a971a8',
      );
      expect(
        featuresSha([]),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
    });
  });

  group('attaching', () {
    test('is connected afterwards', () async {
      expect(store.connected, false);
      await store.attach(target());
      expect(store.connected, true);
    });

    test('refuses server-evaluated keys', () async {
      await store.attach(target('default/env-1/server-key'));
      expect(store.connected, false);
      repo.notify(SSEResultState.features, [_feature('a', 1)]);
      await _settle();
      expect(redis.data, isEmpty);
    });

    test('does nothing when Redis is empty', () async {
      await store.attach(target());
      expect(repo.readyness, Readyness.NotReady);
    });

    test('loads the stored features into the repository', () async {
      external([_feature('a', 2, value: 'stored')]);
      await store.attach(target());
      expect(repo.readyness, Readyness.Ready);
      expect(repo.evaluate('key-a').value, 'stored');
      await _settle();
      expect(redis.setAllCalls, 0, reason: 'its own features are not written');
    });
  });

  group('a full set of features', () {
    setUp(() => store.attach(target()));

    test('is written with its SHA', () async {
      repo.notify(SSEResultState.features, [
        _feature('a', 1),
        _feature('b', 1),
      ]);
      await _settle();
      expect(stored().map((f) => f.id), unorderedEquals(['a', 'b']));
      expect(redis.data[_shaKey], featuresSha(stored()));
    });

    test('is not written when Redis already has it', () async {
      external([_feature('a', 1)]);
      repo.notify(SSEResultState.features, [_feature('a', 1)]);
      await _settle();
      expect(redis.setAllCalls, 0);
    });

    test('is not written when Redis has newer features', () async {
      external([_feature('a', 5)]);
      repo.notify(SSEResultState.features, [_feature('a', 4)]);
      await _settle();
      expect(stored().single.version, 5);
      expect(redis.setAllCalls, 0);
    });

    test('is merged with features another process wrote', () async {
      external([_feature('a', 5), _feature('b', 1)]);
      repo.notify(SSEResultState.features, [
        _feature('a', 4),
        _feature('b', 2),
      ]);
      await _settle();
      final versions = {for (final f in stored()) f.id: f.version};
      expect(versions, {'a': 5, 'b': 2});
    });

    test('missing a feature removes it, though no version changed', () async {
      repo.notify(SSEResultState.features, [
        _feature('a', 1),
        _feature('b', 1),
      ]);
      await _settle();
      repo.notify(SSEResultState.features, [_feature('b', 1)]);
      await _settle();
      expect(stored().map((f) => f.id), ['b']);
      expect(redis.data[_shaKey], featuresSha(stored()));
    });

    test('missing one another process added since keeps it', () async {
      repo.notify(SSEResultState.features, [_feature('a', 1)]);
      await _settle();
      // a newer process wrote a feature this one has not heard of yet
      external([_feature('a', 1), _feature('kwong', 1)]);
      repo.notify(SSEResultState.features, [_feature('a', 2)]);
      await _settle();
      final versions = {for (final f in stored()) f.id: f.version};
      expect(versions, {'a': 2, 'kwong': 1});
    });

    test('is retried when another process writes during the write', () async {
      var interrupted = false;
      redis.beforeExec = () {
        if (!interrupted) {
          interrupted = true;
          external([_feature('c', 1)]);
        }
      };
      repo.notify(SSEResultState.features, [_feature('a', 1)]);
      await _settle();
      expect(redis.setAllCalls, 2);
      expect(stored().map((f) => f.id), unorderedEquals(['a', 'c']));
    });

    test('gives up after retryUpdateCount attempts', () async {
      var n = 0;
      redis.beforeExec = () => external([_feature('other', ++n)]);
      repo.notify(SSEResultState.features, [_feature('a', 1)]);
      await _settle();
      expect(redis.setAllCalls, 3);
      expect(stored().map((f) => f.id), ['other']);
    });

    // conformance: own-store-is-a-store
    for (final (source, written) in [
      ('my-cache-store', false),
      ('my-cache', true),
    ]) {
      test(
        'features from $source are ${written ? '' : 'not '}written',
        () async {
          repo.notify(SSEResultState.features, [
            _feature('tofu', 1),
          ], source: source);
          await _settle();
          expect(redis.data.containsKey(_featuresKey), written);
        },
      );
    }

    test('features another store supplied are not written', () async {
      repo.notify(SSEResultState.features, [
        _feature('chago', 0),
      ], source: 'local-yaml-store');
      repo.notify(
        SSEResultState.feature,
        _feature('fiona', 0),
        source: 'local-yaml-store',
      );
      await _settle();
      expect(redis.data, isEmpty);
    });

    test('its own updates are ignored', () async {
      repo.notify(SSEResultState.features, [
        _feature('a', 1),
      ], source: redisStoreSource);
      await _settle();
      expect(redis.data, isEmpty);
    });
  });

  group('a single feature', () {
    setUp(() => store.attach(target()));

    test('is added', () async {
      external([_feature('a', 1)]);
      repo.notify(SSEResultState.feature, _feature('b', 1));
      await _settle();
      expect(stored().map((f) => f.id), unorderedEquals(['a', 'b']));
    });

    test('replaces an older version', () async {
      external([_feature('a', 1)]);
      repo.notify(SSEResultState.feature, _feature('a', 2));
      await _settle();
      expect(stored().single.version, 2);
    });

    test('does not replace the same or a newer version', () async {
      external([_feature('a', 3)]);
      repo.notify(SSEResultState.feature, _feature('a', 3));
      repo.notify(SSEResultState.feature, _feature('a', 2));
      await _settle();
      expect(stored().single.version, 3);
      expect(redis.setAllCalls, 0);
    });

    test('is not written alone when Redis holds nothing', () async {
      repo.notify(SSEResultState.feature, _feature('ling', 1));
      await _settle();
      expect(redis.data, isEmpty);
    });

    test(
      'is merged with the last features seen when Redis lost them',
      () async {
        repo.notify(SSEResultState.features, [
          _feature('ling', 1),
          _feature('orm', 1),
        ]);
        await _settle();
        // the features expire, or are unreadable, but the SHA remains
        redis.set(_featuresKey, 'not json');
        repo.notify(SSEResultState.feature, _feature('kwong', 1));
        await _settle();
        expect(
          stored().map((f) => f.id),
          unorderedEquals(['ling', 'orm', 'kwong']),
        );
      },
    );

    test('stops watching when a write fails', () async {
      external([_feature('ling', 1)]);
      redis.failSetAll = true;
      repo.notify(SSEResultState.feature, _feature('orm', 1));
      await _settle();
      expect(redis.watching, isFalse);
    });
  });

  group('a deleted feature', () {
    setUp(() => store.attach(target()));

    test('is removed', () async {
      external([_feature('a', 1), _feature('b', 1)]);
      await store.refresh(); // the store has seen Redis's features
      repo.notify(SSEResultState.deleteFeature, _feature('a', 1));
      await _settle();
      expect(stored().map((f) => f.id), ['b']);
    });

    test('is removed even if another process wrote first', () async {
      // the deletion comes from FeatureHub: it holds whatever else was
      // written
      external([_feature('a', 1), _feature('b', 1)]);
      repo.notify(SSEResultState.deleteFeature, _feature('a', 1));
      await _settle();
      expect(stored().map((f) => f.id), ['b']);
    });

    test('leaves a feature made again with the same key', () async {
      external([_feature('juad', 1, key: 'chago')]);
      await store.refresh();
      external([_feature('tofu', 1, key: 'chago')]);
      repo.notify(
        SSEResultState.deleteFeature,
        _feature('juad', 1, key: 'chago'),
      );
      await _settle();
      expect(stored().map((f) => f.id), ['tofu']);
    });

    test('that is not stored changes nothing', () async {
      external([_feature('a', 1)]);
      repo.notify(SSEResultState.deleteFeature, _feature('x', 1));
      await _settle();
      expect(redis.setAllCalls, 0);
    });
  });

  group('refreshing', () {
    test('loads features another process wrote', () async {
      await store.attach(target());
      external([_feature('a', 9, value: 'from elsewhere')]);
      await store.refresh();
      expect(repo.evaluate('key-a').value, 'from elsewhere');
    });

    // FeatureHub renames a feature without giving it a new version, so Redis
    // is not written, and still has the old key
    for (final full in [true, false]) {
      test('does not undo a rename FeatureHub sent, by '
          '${full ? 'a full set' : 'a single feature'}', () async {
        final old = _feature('a', 1, key: 'fiona');
        final renamed = _feature('a', 1, key: 'chago');
        await store.attach(target());
        repo.notify(SSEResultState.features, [old]);
        await _settle();
        full
            ? repo.notify(SSEResultState.features, [renamed])
            : repo.notify(SSEResultState.feature, renamed);
        await _settle();
        external([old, _feature('b', 1)]);
        await store.refresh();
        expect(repo.getString('key-b'), 'b-v1');
        expect(
          [repo.getString('fiona'), repo.getString('chago')],
          [null, 'a-v1'],
        );
      });
    }

    for (final sends in [false, true]) {
      test(
        'takes a rename another process wrote, of a feature FeatureHub has '
        'not sent this one${sends ? ', though it has sent another' : ''}',
        () async {
          external([_feature('a', 1, key: 'fiona'), _feature('b', 1)]);
          await store.attach(target());
          if (sends) {
            repo.notify(SSEResultState.feature, _feature('b', 2));
            await _settle();
          }
          final renamed = _feature('a', 1, key: 'chago');
          external([renamed, _feature('b', 3)]);
          await store.refresh();
          expect(repo.getString('key-b'), 'b-v3');
          expect(
            [repo.getString('fiona'), repo.getString('chago')],
            [null, 'a-v1'],
          );
          // and it is what is written if Redis loses them
          redis.data.clear();
          repo.notify(SSEResultState.feature, _feature('b', 4));
          await _settle();
          expect(stored().firstWhere((f) => f.id == 'a').key, 'chago');
        },
      );
    }

    for (final when in ['before Redis has any', 'while it connects', 'twice']) {
      test('does not undo a rename sent as a single feature before any full '
          'set ($when)', () async {
        final old = _feature('a', 1, key: 'fiona');
        final renamed = _feature('a', 1, key: 'chago');
        if (when == 'while it connects') {
          external([old]);
          redis.hold();
          final attaching = store.attach(target());
          repo.notify(SSEResultState.feature, renamed);
          await _settle();
          redis.release();
          await attaching;
        } else {
          await store.attach(target());
          if (when == 'twice') repo.notify(SSEResultState.feature, old);
          repo.notify(SSEResultState.feature, renamed);
        }
        await _settle();
        external([old, _feature('b', 1)]);
        await store.refresh();
        expect(repo.getString('key-b'), 'b-v1');
        expect(
          [repo.getString('fiona'), repo.getString('chago')],
          [null, 'a-v1'],
        );
        // nor when what is remembered is written
        redis.data.clear();
        repo.notify(SSEResultState.feature, _feature('b', 2));
        await _settle();
        expect(stored().firstWhere((f) => f.id == 'a').key, 'chago');
      });
    }

    test('does nothing when Redis has not changed', () async {
      external([_feature('a', 1)]);
      await store.attach(target());
      final updates = <RawFeatureUpdate>[];
      final sub = repo.rawFeatureUpdates.listen(updates.add);
      await store.refresh();
      await _settle();
      expect(updates, isEmpty);
      await sub.cancel();
    });

    test('happens every refreshInterval', () async {
      final timed = RedisFeatureStore(
        redis,
        refreshInterval: const Duration(milliseconds: 20),
      );
      await timed.attach(target());
      external([_feature('a', 1, value: 'timed')]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(repo.evaluate('key-a').value, 'timed');
      await timed.close();
    });
  });

  /// The repository's features, as `id: version`.
  Map<String, int> held() => {
    for (final f in repo.featureStates) f.id: f.version,
  };

  Map<String, int> storedVersions() => {
    for (final f in stored()) f.id: f.version,
  };

  group('FeatureHub answering before the stored features are read', () {
    test('its full set is not replaced by the stored one', () async {
      external([_feature('ling', 1), _feature('tofu', 1)]);
      redis.hold();
      final attaching = store.attach(target());
      repo.notify(SSEResultState.features, [
        _feature('ling', 1),
        _feature('orm', 1),
      ]);
      await _settle();
      final sources = <String>[];
      final sub = repo.rawFeatureUpdates.listen((u) => sources.add(u.source));
      redis.release();
      await attaching;
      await _settle();
      expect(sources, isEmpty);
      expect(held(), {'ling': 1, 'orm': 1});
      // tofu was in Redis before the full set that leaves it out
      expect(storedVersions(), {'ling': 1, 'orm': 1});
      await sub.cancel();
    });

    test('what follows its full set is written too', () async {
      redis.hold();
      final attaching = store.attach(target());
      repo.notify(SSEResultState.features, [
        _feature('ling', 1),
        _feature('orm', 1),
      ]);
      repo.notify(SSEResultState.feature, _feature('ling', 2));
      repo.notify(SSEResultState.deleteFeature, _feature('orm', 1));
      await _settle();
      redis.release();
      await attaching;
      await _settle();
      expect(storedVersions(), {'ling': 2});
      expect(held(), {'ling': 2});
    });

    // conformance: redis-follows-first
    for (final redisHas in ['nothing', 'the feature', 'an older one']) {
      for (final older in [false, true]) {
        test('${older ? 'an older copy' : 'the same version with a lock'} '
            'sent after its full set ${older ? 'changes nothing' : 'is written'}'
            ' (Redis has $redisHas)', () async {
          if (redisHas != 'nothing') {
            external([_feature('tofu', redisHas == 'the feature' ? 5 : 4)]);
          }
          redis.hold();
          final attaching = store.attach(target());
          repo.notify(SSEResultState.features, [
            _feature('tofu', 5),
            _feature('juad', 1),
          ]);
          final again = _feature('tofu', older ? 4 : 5)..l = true;
          repo.notify(SSEResultState.feature, again);
          await _settle();
          redis.release();
          await attaching;
          await _settle();
          final tofu = stored().firstWhere((f) => f.id == 'tofu');
          expect(tofu.version, 5);
          // (Redis's own copy is only replaced by a newer version)
          expect(tofu.l, !older && redisHas != 'the feature');
          await store.refresh();
          expect(
            repo.featureStates.firstWhere((f) => f.id == 'tofu').l,
            !older,
          );
        });
      }
    }

    test('a single feature is kept with the stored ones', () async {
      external([_feature('ling', 1)]);
      redis.hold();
      final attaching = store.attach(target());
      repo.notify(SSEResultState.feature, _feature('orm', 1));
      await _settle();
      redis.release();
      await attaching;
      await _settle();
      expect(repo.readyness, Readyness.Ready);
      expect(held(), {'ling': 1, 'orm': 1});
      expect(storedVersions(), {'ling': 1, 'orm': 1});
    });
  });

  group('a single update before the stored features are read', () {
    // refreshInterval is 5 minutes: nothing here waits for it
    test('leaves the stored set and the feature once attached', () async {
      external([_feature('ling', 1)]);
      redis.hold();
      final attaching = store.attach(target());
      repo.notify(SSEResultState.feature, _feature('orm', 1));
      await _settle();
      redis.release();
      await attaching;
      expect(repo.readyness, Readyness.Ready);
      expect(held(), {'ling': 1, 'orm': 1});
    });

    test('leaves the stored set without a deleted feature', () async {
      external([_feature('ling', 1), _feature('orm', 1)]);
      redis.hold();
      final attaching = store.attach(target());
      repo.notify(SSEResultState.deleteFeature, _feature('orm', 1));
      await _settle();
      redis.release();
      await attaching;
      expect(repo.readyness, Readyness.Ready);
      expect(held(), {'ling': 1});
      expect(storedVersions(), {'ling': 1});
    });
  });

  group('a removal that could not be written', () {
    setUp(() async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [
        _feature('ling', 1),
        _feature('orm', 1),
      ]);
      await _settle();
    });

    /// Sends an update whose write is given up, as the connection fails or
    /// (if [contended]) as another process writes [theirs] every time.
    Future<void> giveUp(
      SSEResultState state,
      Object data, {
      List<FeatureState>? contended,
    }) async {
      if (contended != null) {
        redis.beforeExec = () => external(contended);
      } else {
        redis.failSetAll = true;
      }
      final given = redis.setAllCalls + (contended == null ? 1 : 3);
      repo.notify(state, data);
      // (every attempt, however slow the machine: one made after the
      // contention ends would succeed)
      for (var i = 0; redis.setAllCalls < given && i < 200; i++) {
        await _settle();
      }
      await _settle();
      redis.beforeExec = null;
      redis.failSetAll = false;
    }

    final removals = {
      'a deletion': (SSEResultState.deleteFeature, _feature('orm', 1)),
      'a full set': (SSEResultState.features, [_feature('ling', 1)]),
    };
    for (final MapEntry(key: name, value: (state, data)) in removals.entries) {
      for (final contended in [false, true]) {
        test(
          'is remembered: $name, ${contended ? 'contended' : 'failed'}',
          () async {
            final theirs = [_feature('ling', 2), _feature('orm', 1)];
            await giveUp(state, data, contended: contended ? theirs : null);
            external(theirs);
            final writes = redis.setAllCalls;

            await store.refresh();
            expect(held(), {'ling': 2});
            expect(storedVersions(), {'ling': 2, 'orm': 1});
            expect(redis.setAllCalls, writes, reason: 'a refresh only reads');

            repo.notify(SSEResultState.feature, _feature('fiona', 1));
            await _settle();
            expect(storedVersions(), {'ling': 2, 'fiona': 1});

            // forgotten once written
            external([_feature('ling', 2), _feature('orm', 1)]);
            await store.refresh();
            expect(held(), {'ling': 2, 'orm': 1});
          },
        );
      }
    }

    for (final MapEntry(key: name, value: (state, data)) in removals.entries) {
      test('is remembered for a version never written: $name', () async {
        await giveUp(SSEResultState.feature, _feature('orm', 3));
        await giveUp(state, data);
        final theirs = [_feature('ling', 2), _feature('orm', 3)];
        external(theirs);
        await store.refresh();
        expect(held(), {'ling': 2});

        repo.notify(SSEResultState.feature, _feature('fiona', 1));
        await _settle();
        expect(storedVersions(), {'ling': 2, 'fiona': 1});
      });
    }

    for (final MapEntry(key: name, value: (state, data)) in removals.entries) {
      for (final contended in [false, true]) {
        final how = contended ? 'contended' : 'failed';
        test('is remembered for a version only the write read: $name, '
            '$how', () async {
          external([_feature('ling', 1), _feature('orm', 2)]);
          final theirs = [_feature('ling', 2), _feature('orm', 2)];
          await giveUp(state, data, contended: contended ? theirs : null);
          external(theirs);
          await store.refresh();
          expect(held(), {'ling': 2});

          repo.notify(SSEResultState.feature, _feature('fiona', 1));
          await _settle();
          expect(storedVersions(), {'ling': 2, 'fiona': 1});
        });
      }
    }

    test('is written by the next update without a refresh', () async {
      await giveUp(SSEResultState.deleteFeature, _feature('orm', 1));
      repo.notify(SSEResultState.feature, _feature('fiona', 1));
      await _settle();
      expect(storedVersions(), {'ling': 1, 'fiona': 1});
    });

    test('keeps a newer version another process stored', () async {
      await giveUp(SSEResultState.deleteFeature, _feature('orm', 1));
      external([_feature('ling', 1), _feature('orm', 2)]);
      await store.refresh();
      expect(held(), {'ling': 1, 'orm': 2});
      repo.notify(SSEResultState.feature, _feature('fiona', 1));
      await _settle();
      expect(storedVersions(), {'ling': 1, 'orm': 2, 'fiona': 1});
    });

    test('keeps a feature FeatureHub sends again', () async {
      await giveUp(SSEResultState.deleteFeature, _feature('orm', 1));
      repo.notify(SSEResultState.feature, _feature('orm', 1));
      await _settle();
      expect(held(), {'ling': 1, 'orm': 1});
      expect(storedVersions(), {'ling': 1, 'orm': 1});
    });

    test('keeps a feature FeatureHub sent again while it waited', () async {
      redis.failSetAll = true;
      repo.notify(SSEResultState.deleteFeature, _feature('orm', 1));
      repo.notify(SSEResultState.feature, _feature('orm', 1));
      await _settle();
      redis.failSetAll = false;
      external([_feature('ling', 2), _feature('orm', 1)]);
      await store.refresh();
      expect(held(), {'ling': 2, 'orm': 1});
    });
  });

  group('features another process wrote', () {
    /// How many times this store has given the repository features.
    late int loads;

    setUp(() {
      loads = 0;
      repo.rawFeatureUpdates.listen((u) {
        if (u.source == redisStoreSource) loads++;
      });
    });

    test('and merged into a write, are loaded by the next refresh', () async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      external([_feature('ling', 1), _feature('orm', 2)]);
      repo.notify(SSEResultState.feature, _feature('ling', 2));
      await _settle();
      expect(storedVersions(), {'ling': 2, 'orm': 2});

      await store.refresh();
      await store.refresh();
      await _settle();
      expect(held(), {'ling': 2, 'orm': 2});
      expect(loads, 1);
    });

    test('before FeatureHub sent an older set, are loaded by the next '
        'refresh', () async {
      await store.attach(target());
      external([_feature('ling', 1), _feature('orm', 2)]);
      repo.notify(SSEResultState.features, [
        _feature('ling', 1),
        _feature('orm', 1),
      ]);
      await _settle();
      expect(redis.setAllCalls, 0);

      await store.refresh();
      await store.refresh();
      await _settle();
      expect(held(), {'ling': 1, 'orm': 2});
      expect(loads, 1);
    });

    test('are not loaded again after its own write', () async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      await store.refresh();
      await _settle();
      expect(loads, 0);
    });

    test('do not replace a feature waiting to be written', () async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      external([_feature('ling', 2)]);
      redis.hold();
      final refreshing = store.refresh();
      repo.notify(SSEResultState.feature, _feature('orm', 1));
      await _settle();
      redis.release();
      await refreshing;
      expect(held().keys, contains('orm'));
      await _settle();
      expect(storedVersions(), {'ling': 2, 'orm': 1});

      await store.refresh();
      expect(held(), {'ling': 2, 'orm': 1});
    });

    test('do not replace one that arrives as they are loaded', () async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      external([_feature('ling', 2)]);
      // the repository has it, but has not told its listeners yet
      redis.afterGet = (key) {
        if (key != _featuresKey) return;
        redis.afterGet = null;
        repo.notify(SSEResultState.feature, _feature('orm', 1));
      };
      await store.refresh();
      expect(held().keys, contains('orm'));
      await _settle();
      await store.refresh();
      expect(held(), {'ling': 2, 'orm': 1});
    });

    test('do not replace one whose write was given up', () async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      redis.failSetAll = true;
      repo.notify(SSEResultState.feature, _feature('orm', 1));
      await _settle();
      redis.failSetAll = false;
      external([_feature('ling', 2)]);
      await store.refresh();
      expect(held(), {'ling': 2, 'orm': 1});
    });

    test('remove one that was given up but has been written since', () async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      redis.failSetAll = true;
      repo.notify(SSEResultState.feature, _feature('orm', 1));
      await _settle();
      redis.failSetAll = false;
      repo.notify(SSEResultState.feature, _feature('orm', 2));
      await _settle();
      expect(storedVersions(), {'ling': 1, 'orm': 2});
      // another process hears that orm was deleted
      external([_feature('ling', 1)]);
      await store.refresh();
      expect(held(), {'ling': 1});
    });

    test('are removed by a full set that was waiting when they were '
        'read', () async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      external([_feature('ling', 1), _feature('chago', 1)]);
      redis.hold();
      final refreshing = store.refresh();
      repo.notify(SSEResultState.features, [
        _feature('ling', 1),
        _feature('orm', 1),
      ]);
      await _settle();
      redis.release();
      await refreshing;
      await _settle();
      expect(storedVersions(), {'ling': 1, 'orm': 1});
      expect(held(), {'ling': 1, 'orm': 1});
    });
  });

  // feature-store.yaml redis_store.on_update.FeaturesReceived,
  // full_set_with_older and before_a_full_set
  group('an update that could not be written', () {
    /// FeatureHub sends [feature], which cannot be written.
    Future<void> unwritten(FeatureState feature) async {
      redis.failSetAll = true;
      repo.notify(SSEResultState.feature, feature);
      await _settle();
      redis.failSetAll = false;
    }

    Future<void> set(List<FeatureState> features) async {
      repo.notify(SSEResultState.features, features);
      await _settle();
    }

    // conformance redis-removes-unwritten
    test('and another process stored is removed by a full set', () async {
      await store.attach(target());
      await set([_feature('ling', 1)]);
      await unwritten(_feature('orm', 1));
      external([
        _feature('ling', 1),
        _feature('orm', 1),
        _feature('chago', 1), // which this process never had
      ]);
      await set([_feature('ling', 1)]);
      expect(storedVersions(), {'ling': 1, 'chago': 1});
      await store.refresh();
      expect(held(), {'ling': 1, 'chago': 1});
    });

    test('is kept if the stored one is newer', () async {
      await store.attach(target());
      await set([_feature('ling', 1)]);
      await unwritten(_feature('orm', 1));
      external([_feature('ling', 1), _feature('orm', 2)]);
      await set([_feature('ling', 1)]);
      expect(storedVersions(), {'ling': 1, 'orm': 2});
    });

    // conformance redis-older-set-keeps-newer
    for (final emptied in [false, true]) {
      test('is newer than a full set\'s${emptied ? ', with Redis emptied' : ''}'
          '', () async {
        await store.attach(target());
        await set([_feature('ling', 1)]);
        await unwritten(_feature('ling', 5));
        if (emptied) redis.data.clear();
        await set([_feature('ling', 1)]);
        expect(held(), {'ling': 5});
        expect(storedVersions(), {'ling': 5});
        await store.refresh();
        expect(held(), {'ling': 5});
      });
    }

    test('is replaced by an older one with another key', () async {
      await store.attach(target());
      await set([_feature('ling', 1)]);
      await unwritten(_feature('ling', 5));
      redis.data.clear();
      await set([_feature('ling', 1, key: 'lingling')]);
      expect(stored().single.key, 'lingling');
      expect(stored().single.version, 1);
    });

    // conformance redis-first-set-after-singles
    test('as there was no full set, is newer than the first', () async {
      await store.attach(target());
      repo.notify(SSEResultState.feature, _feature('ling', 5));
      repo.notify(SSEResultState.feature, _feature('orm', 5));
      repo.notify(SSEResultState.deleteFeature, _feature('orm', 5));
      await _settle();
      expect(redis.data, isEmpty);
      await set([_feature('ling', 1), _feature('orm', 1)]);
      expect(storedVersions(), {'ling': 5, 'orm': 1});
      expect(held(), {'ling': 5, 'orm': 1});
    });
  });

  // feature-store.yaml redis_store.attach.on_error.first_write_given_up;
  // conformance store-first-write-given-up
  group('the first write', () {
    for (final (name, connecting) in [
      ('after Redis could not be read', false),
      ('of a set sent while the store connects', true),
    ]) {
      for (final next in ['a refresh', 'an update', 'a deletion']) {
        test('$name is tried until it succeeds, by $next', () async {
          external([_feature('ling', 1), _feature('chago', 1)]);
          final set = [_feature('ling', 2), _feature('orm', 1)];
          redis.failSetAll = true;
          if (connecting) {
            redis.hold();
            final attaching = store.attach(target());
            repo.notify(SSEResultState.features, set);
            await _settle();
            redis.release();
            await attaching;
          } else {
            redis.failGet = true;
            await store.attach(target());
            repo.notify(SSEResultState.features, set);
            await _settle();
            redis.failGet = false;
          }
          await _settle();
          for (var i = 0; i < 2; i++) {
            await expectLater(store.refresh(), throwsStateError);
            expect(storedVersions(), {'ling': 1, 'chago': 1});
            expect(held(), {'ling': 2, 'orm': 1});
          }

          external([
            _feature('ling', 1),
            _feature('chago', 1),
            _feature('juad', 1),
          ]);
          redis.failSetAll = false;
          final expected = {'ling': 2, 'orm': 1, 'juad': 1};
          if (next == 'an update') {
            repo.notify(SSEResultState.feature, _feature('orm', 2));
            expected['orm'] = 2;
          } else if (next == 'a deletion') {
            repo.notify(SSEResultState.deleteFeature, _feature('orm', 1));
            expected.remove('orm');
          }
          await _settle();
          await store.refresh();
          expect(storedVersions(), expected);
          expect(held(), expected);

          // from then on a refresh only reads
          redis.data.clear();
          await store.refresh();
          expect(redis.data, isEmpty);
          expect(held(), expected);
        });
      }
    }

    test('of a single feature leaves the stored ones loaded', () async {
      external([_feature('ling', 1), _feature('chago', 1)]);
      redis
        ..failGet = true
        ..failSetAll = true;
      await store.attach(target());
      repo.notify(SSEResultState.feature, _feature('ling', 2));
      await _settle();
      redis.failGet = false;
      await expectLater(store.refresh(), throwsStateError);
      expect(held(), {'ling': 2, 'chago': 1});
    });
  });

  // featurehub-protocol.yaml conformance errors-in-logs
  test(
    'a Redis server\'s error is logged with no more than its code',
    () async {
      final said = <String>[];
      final sub = Logger.root.onRecord.listen(
        (r) => said.add('${r.message} ${r.error ?? ''}'),
      );
      addTearDown(sub.cancel);
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) {
        socket.listen((_) {
          socket.write(
            '-ERR unknown command `AUTH`, with args beginning with: `ling`, '
            '`always-wonder`\r\n',
          );
        }, onError: (_) {});
      });
      for (final login in ['ling:always-wonder@', '']) {
        final url = 'redis://${login}127.0.0.1:${server.port}';
        if (login.isNotEmpty) {
          await expectLater(
            RedisFeatureStore.fromUrl(url),
            throwsA(
              predicate((e) {
                said.add('$e');
                return true;
              }),
            ),
          );
        }
        final lazy = RedisFeatureStore.lazy(url);
        await lazy.attach(target());
        repo.notify(SSEResultState.features, [_feature('ling', 1)]);
        await _settle();
        await lazy.close();
      }
      expect(said.where((s) => s.contains('ERR')), hasLength(greaterThan(2)));
      expect(said.join('\n'), isNot(contains('always-wonder')));
      expect(said.join('\n'), isNot(contains('AUTH')));
    },
  );

  group('when Redis holds no features', () {
    setUp(() => store.attach(target()));

    test('a single feature writes the whole set, though that could not be '
        'written before', () async {
      redis.failSetAll = true;
      repo.notify(SSEResultState.features, [
        _feature('ling', 1),
        _feature('orm', 1),
      ]);
      await _settle();
      redis.failSetAll = false;
      expect(redis.data, isEmpty);
      repo.notify(SSEResultState.feature, _feature('orm', 2));
      await _settle();
      expect(storedVersions(), {'ling': 1, 'orm': 2});
    });

    test('a full set is written though its SHA is still there', () async {
      final features = [_feature('ling', 1), _feature('orm', 1)];
      repo.notify(SSEResultState.features, features);
      await _settle();
      redis.data.remove(_featuresKey);
      repo.notify(SSEResultState.features, features);
      await _settle();
      expect(storedVersions(), {'ling': 1, 'orm': 1});
    });

    test('a deletion writes the others', () async {
      repo.notify(SSEResultState.features, [
        _feature('ling', 1),
        _feature('orm', 1),
      ]);
      await _settle();
      redis.data.clear();
      repo.notify(SSEResultState.deleteFeature, _feature('orm', 1));
      await _settle();
      expect(storedVersions(), {'ling': 1});
    });

    test(
      'a deletion writes the others, though none had been written',
      () async {
        redis.failSetAll = true;
        repo.notify(SSEResultState.features, [
          _feature('ling', 1),
          _feature('orm', 1),
        ]);
        await _settle();
        redis.failSetAll = false;
        repo.notify(SSEResultState.deleteFeature, _feature('orm', 1));
        await _settle();
        expect(redis.data, isNotEmpty);
        expect(storedVersions(), {'ling': 1});
      },
    );

    test('a refresh writes nothing; the next full set does', () async {
      final features = [_feature('ling', 1)];
      repo.notify(SSEResultState.features, features);
      await _settle();
      redis.data.clear();
      await store.refresh();
      await _settle();
      expect(redis.data, isEmpty);
      expect(held(), {'ling': 1});
      repo.notify(SSEResultState.features, features);
      await _settle();
      expect(storedVersions(), {'ling': 1});
    });
  });

  test(
    'with Redis out of reach, the provider logs it and carries on',
    () async {
      redis.failGet = true;
      final logged = <LogRecord>[];
      final sub = Logger.root.onRecord.listen(logged.add);
      final provider = FeatureHubProvider(
        host: 'http://edge',
        apiKey: _apiKey,
        stores: [store],
        transportFactory: (target) =>
            _FixedTransport(target.repository, [_feature('ling', 1)]),
      );
      await provider.initializeProvider(
        const EvaluationContext(attributes: {}),
      );
      await _settle();
      final result = await provider.getStringFlag('key-ling', 'default');
      expect(result.value, 'ling-v1');
      expect(store.connected, false);
      expect(
        logged.map((r) => r.message),
        contains(
          'RedisFeatureStore: Redis could not be read, and will be tried again',
        ),
      );
      await provider.shutdownProvider();
      await sub.cancel();
    },
  );

  test('a strategy type this SDK does not know is stored as it came', () async {
    final pastry = {
      ..._feature('pastry', 1).toJson(),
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
    };
    await redis.set(_featuresKey, jsonEncode([pastry]));
    await redis.set(_shaKey, 'another process');
    await store.attach(target());
    expect(repo.getString('key-pastry'), 'pastry-v1');

    // another feature is written: the unknown attribute is kept
    repo.notify(SSEResultState.feature, _feature('ling', 1));
    await _settle();
    final written = (jsonDecode(redis.data[_featuresKey]!) as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((f) => f['id'] == 'pastry');
    expect(
      ((written['strategies'] as List).single as Map)['attributes'],
      ((pastry['strategies'] as List).single as Map)['attributes'],
    );
  });

  group('attached again after closing', () {
    test('stores and loads features for the new repository', () async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      await store.close();
      expect(store.connected, false);

      final first = repo;
      repo = ClientFeatureRepository();
      await store.attach(target());
      expect(store.connected, true);
      expect(repo.getString('key-ling'), 'ling-v1', reason: 'loaded');
      repo.notify(SSEResultState.feature, _feature('orm', 1));
      // the first repository is no longer followed
      first.notify(SSEResultState.feature, _feature('fiona', 1));
      await _settle();
      expect(stored().map((f) => f.id), unorderedEquals(['ling', 'orm']));
      first.shutdown();
    });

    test('forgets the features of the environment before', () async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      await store.close();

      repo.shutdown();
      repo = ClientFeatureRepository();
      await store.attach(target('default/env-2/key*secret'));
      expect(repo.featureStates, isEmpty);
      repo.notify(SSEResultState.features, [_feature('orm', 1)]);
      await _settle();
      final second = FeatureState.listFromJson(
        jsonDecode(redis.data['featurehub_env-2']!),
      );
      expect(second.map((f) => f.id), ['orm']);
    });

    test('while the first attachment is still loading', () async {
      redis.hold();
      final first = store.attach(target());
      final closing = store.close();
      final second = store.attach(target());
      redis.release();
      await Future.wait([first, closing, second]);
      expect(store.connected, true);
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      expect(redis.setAllCalls, 1, reason: 'followed once');
    });

    test('when a provider that was not ready is initialized again', () async {
      final opened = <FakeRedis>[];
      final shared = redis.data;
      final lazy = RedisFeatureStore(
        ReconnectingRedisCommands(() async {
          opened.add(FakeRedis()..data.addAll(shared));
          return opened.last;
        }),
        backoff: const Duration(milliseconds: 1),
      );
      var answers = false;
      final p = FeatureHubProvider(
        environment: const {},
        host: 'http://edge',
        apiKey: _apiKey,
        stores: [lazy],
        waitForReady: const Duration(milliseconds: 20),
        transportFactory: (target) => answers
            ? _FixedTransport(target.repository, [_feature('ling', 1)])
            : _SilentTransport(),
      );
      const context = EvaluationContext(attributes: {});
      await expectLater(p.initializeProvider(context), throwsException);
      expect(opened.single.closed, false, reason: 'it keeps trying');

      answers = true;
      await p.initializeProvider(context);
      await _settle();
      expect(opened.first.closed, true);
      expect(lazy.connected, true);
      expect(opened, hasLength(2));
      expect(opened.last.data[_featuresKey], contains('ling-v1'));
      await p.shutdownProvider();
      expect(opened.last.closed, true);
      await lazy.refresh();
      expect(opened, hasLength(2), reason: 'closed: it does not reconnect');
    });
  });

  test('closing stops following updates and closes Redis', () async {
    await store.attach(target());
    await store.close();
    expect(store.connected, false);
    expect(redis.closed, true);
    repo.notify(SSEResultState.features, [_feature('a', 1)]);
    await _settle();
    expect(redis.data, isEmpty);
  });

  test('a refresh interval must be more than zero', () {
    for (final interval in [Duration.zero, const Duration(seconds: -1)]) {
      expect(
        () => RedisFeatureStore(redis, refreshInterval: interval),
        throwsArgumentError,
      );
    }
  });

  test('refreshes go on after Redis is out of reach at the start', () async {
    redis.failGet = true;
    final timed = RedisFeatureStore(
      redis,
      refreshInterval: const Duration(milliseconds: 10),
    );
    await timed.attach(target());
    expect(timed.connected, false);
    expect(timed.connected, false);
    redis.failGet = false;
    external([_feature('ling', 1)]);
    await _settle();
    await _settle();
    expect(timed.connected, true);
    expect(held(), {'ling': 1});
    await timed.close();
  });

  group('with Redis out of reach at the start, what FeatureHub sent is written '
      'once it is back', () {
    late RedisFeatureStore timed;

    setUp(() async {
      redis.failGet = true;
      timed = RedisFeatureStore(redis);
      await timed.attach(target());
      expect(timed.connected, false);
    });
    tearDown(() => timed.close());

    test('to an empty Redis', () async {
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      redis.failGet = false;
      await timed.refresh();
      expect(storedVersions(), {'ling': 1});
      // once: refreshes then only read
      redis.data.clear();
      await timed.refresh();
      expect(redis.data, isEmpty);
    });

    test('over older features, whose newer ones are kept', () async {
      repo.notify(SSEResultState.features, [
        _feature('ling', 2),
        _feature('orm', 1),
      ]);
      await _settle();
      redis.failGet = false;
      external([_feature('ling', 1), _feature('orm', 3), _feature('juad', 1)]);
      await timed.refresh();
      expect(storedVersions(), {'ling': 2, 'orm': 3});
      await timed.refresh();
      expect(held(), {'ling': 2, 'orm': 3});
    });

    test('a single feature, with those stored', () async {
      repo.notify(SSEResultState.feature, _feature('ling', 2));
      await _settle();
      redis.failGet = false;
      external([_feature('ling', 1), _feature('orm', 1)]);
      await timed.refresh();
      expect(held(), {'ling': 2, 'orm': 1});
      expect(storedVersions(), {'ling': 2, 'orm': 1});
    });

    test('trying again if that write fails too', () async {
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      await _settle();
      redis
        ..failGet = false
        ..failSetAll = true;
      await expectLater(timed.refresh(), throwsStateError);
      expect(redis.data, isEmpty);
      redis.failSetAll = false;
      await timed.refresh();
      expect(storedVersions(), {'ling': 1});
    });
  });

  test(
    'features that are JSON null are unreadable, not an empty set',
    () async {
      external([_feature('ling', 1)]);
      await store.attach(target());
      redis.set(_featuresKey, 'null');
      redis.set(_shaKey, 'other');
      await store.refresh();
      expect(held(), {'ling': 1});
    },
  );

  // conformance: urls-in-logs
  test('an invalid Redis URL is refused without its password', () {
    for (final url in [
      'redis://chago:kwong-pastry@localhost:not-a-port',
      'http://chago:kwong-pastry@localhost:6379',
      'chago:kwong-pastry@localhost:6379',
      'redis://localhost/kwong-pastry@localhost:6379',
      'redis://localhost:6379/kwong-pastry',
      'redis://chago:kwong-pastry%ff@localhost:6379',
    ]) {
      expect(
        () => RedisFeatureStore.lazy(url),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '$e ${e.invalidValue}',
            'text',
            allOf(contains('redis://'), isNot(contains('kwong-pastry'))),
          ),
        ),
      );
    }
  });

  // conformance: redis-emptied-after-merge
  group('once Redis is emptied after a merge', () {
    Future<void> merged() async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [
        _feature('ling', 1),
        _feature('orm', 1),
      ]);
      await _settle();
      // another process deletes ling and adds tofu
      external([_feature('orm', 1), _feature('tofu', 1)]);
      repo.notify(SSEResultState.feature, _feature('orm', 2).toJson());
      await _settle();
      redis.data.clear();
    }

    test('what was written is written again', () async {
      await merged();
      repo.notify(SSEResultState.feature, _feature('orm', 3).toJson());
      await _settle();
      expect(storedVersions(), {'orm': 3, 'tofu': 1});
      await store.refresh();
      expect(held(), {'orm': 3, 'tofu': 1});
    });

    test('with what FeatureHub sent while it was being written', () async {
      await store.attach(target());
      repo.notify(SSEResultState.features, [
        _feature('ling', 1),
        _feature('orm', 1),
        _feature('uni', 1),
      ]);
      await _settle();
      external([
        _feature('ling', 1),
        _feature('orm', 1),
        _feature('uni', 1),
        _feature('tofu', 1),
      ]);
      redis.beforeExec = () {
        redis.beforeExec = null;
        redis.failSetAll = true;
        repo
          ..notify(SSEResultState.feature, _feature('fiona', 1).toJson())
          ..notify(SSEResultState.deleteFeature, _feature('uni', 1).toJson());
      };
      repo.notify(SSEResultState.feature, _feature('orm', 2).toJson());
      await _settle();
      redis
        ..failSetAll = false
        ..data.clear();
      repo.notify(SSEResultState.feature, _feature('orm', 3).toJson());
      await _settle();
      expect(storedVersions(), {'ling': 1, 'orm': 3, 'tofu': 1, 'fiona': 1});
    });
  });

  // conformance: store-late-first-read
  group('Redis first read after FeatureHub has sent its features', () {
    for (final (name, change, expected)
        in <(String, void Function(), Map<String, int>)>[
          ('a refresh', () {}, {'ling': 2}),
          (
            'an update',
            () => repo.notify(
              SSEResultState.feature,
              _feature('ling', 3).toJson(),
            ),
            {'ling': 3},
          ),
          (
            'a new feature',
            () => repo.notify(
              SSEResultState.feature,
              _feature('uni', 1).toJson(),
            ),
            {'ling': 2, 'uni': 1},
          ),
          (
            'a full set',
            () => repo.notify(SSEResultState.features, [_feature('ling', 4)]),
            {'ling': 4},
          ),
          (
            'a deletion',
            () => repo.notify(
              SSEResultState.deleteFeature,
              _feature('never-there', 1).toJson(),
            ),
            {'ling': 2},
          ),
        ]) {
      test('by $name removes what they leave out', () async {
        external([_feature('ling', 1), _feature('chago', 1)]);
        redis.failGet = true;
        await store.attach(target());
        repo.notify(SSEResultState.features, [_feature('ling', 2)]);
        await _settle();
        redis.failGet = false;
        change();
        await _settle();
        if (name == 'a refresh') await store.refresh();
        expect(storedVersions(), expected);
        await store.refresh();
        expect(held(), expected);
      });
    }

    test('writes them if it is empty', () async {
      redis.failGet = true;
      await store.attach(target());
      repo.notify(SSEResultState.features, [_feature('ling', 2)]);
      await _settle();
      redis.failGet = false;
      await store.refresh();
      expect(storedVersions(), {'ling': 2});
    });
  });

  // conformance: store-refused-stays-open
  // featurehub-protocol.yaml transport.replaced_connection.stores
  for (final before in [true, false]) {
    test('works again once a connection rejected ${before ? 'before' : 'after'}'
        ' its first features is replaced', () async {
      final provider = FeatureHubProvider(
        host: 'http://edge',
        apiKey: _apiKey,
        stores: [store],
        waitForReady: const Duration(milliseconds: 50),
        connectionFactory: (_) => FeatureHubConnection(
          repository: repo,
          sendContext: false,
          transport: _FixedTransport(repo, [
            if (!before) _feature('tofu', 1),
          ], rejected: before),
        ),
      );
      addTearDown(provider.shutdownProvider);
      await provider
          .initializeProvider(EvaluationContext(attributes: const {}))
          .catchError((_) {});
      if (!before) repo.notify(SSEResultState.failure, null);
      await _settle();
      expect(repo.connectionFailed, true);

      final second = FeatureHubConnection(
        repository: repo,
        sendContext: false,
        transport: _FixedTransport(repo, [_feature('tofu', 2)]),
      );
      await _settle();
      await second.startAndWait(const Duration(seconds: 1));
      await _settle();
      expect({for (final f in stored()) f.id: f.version}, {'tofu': 2});

      external([_feature('tofu', 3), _feature('juad', 1)]);
      await store.refresh();
      expect(repo.getString('key-tofu'), 'tofu-v3');
      expect(repo.getString('key-juad'), 'juad-v1');
    });
  }

  test('a store given to a second provider goes on for the first', () async {
    external([_feature('ling', 1)]);
    FeatureHubProvider provider(String apiKey) => FeatureHubProvider(
      host: 'http://edge.example.com',
      apiKey: apiKey,
      stores: [store],
      transportFactory: (_) => _SilentTransport(),
      waitForReady: const Duration(milliseconds: 50),
      environment: const {},
    );
    final first = provider(_apiKey);
    await first.initializeProvider(const EvaluationContext(attributes: {}));
    for (final apiKey in ['default/other/key*x', 'default/other/key']) {
      final second = provider(apiKey);
      await expectLater(
        second.initializeProvider(const EvaluationContext(attributes: {})),
        throwsA(anything),
      );
      await second.shutdownProvider();
      expect(store.connected, true, reason: apiKey);
    }
    external([_feature('ling', 2)]);
    await store.refresh();
    expect(first.repository!.featureStates.single.version, 2);
    await first.shutdownProvider();
    expect(store.connected, false);
    expect(redis.closed, true);
  });

  // conformance: store-nothing-valid
  for (final unreadable in ['not json', '{}', '[{}]', '[null]']) {
    test('features that are $unreadable change nothing, and are loaded once '
        'repaired', () async {
      external([_feature('ling', 1)]);
      await store.attach(target());
      redis.set(_shaKey, featuresSha([_feature('ling', 2)]));
      redis.set(_featuresKey, unreadable);
      await store.refresh();
      expect(held(), {'ling': 1});

      // with the same SHA as when they could not be read
      external([_feature('ling', 2)]);
      await store.refresh();
      expect(held(), {'ling': 2});
    });

    test('features that are $unreadable at the start are loaded once '
        'repaired', () async {
      redis.set(_shaKey, featuresSha([_feature('ling', 2)]));
      redis.set(_featuresKey, unreadable);
      await store.attach(target());
      expect(repo.readyness, Readyness.NotReady);

      external([_feature('ling', 2)]);
      await store.refresh();
      expect(held(), {'ling': 2});
    });
  }

  test('features that Redis has lost are loaded once they are back, with the '
      'same SHA', () async {
    external([_feature('ling', 1)]);
    final sha = redis.data[_shaKey];
    redis.data.remove(_featuresKey);
    await store.attach(target());
    expect(repo.readyness, Readyness.NotReady);

    external([_feature('ling', 1)]);
    expect(redis.data[_shaKey], sha);
    await store.refresh();
    expect(held(), {'ling': 1});
  });

  test("a write keeps another process's features beside one that is not "
      'valid', () async {
    external([_feature('ling', 1)]);
    await store.attach(target());
    // another process adds orm, and a type this SDK does not know
    redis.set(_shaKey, 'other');
    redis.set(
      _featuresKey,
      jsonEncode([
        _feature('ling', 1).toJson(),
        _feature('orm', 1).toJson(),
        {..._feature('uni', 1).toJson(), 'type': 'COLOUR'},
      ]),
    );
    repo.notify(SSEResultState.feature, _feature('ling', 2).toJson());
    await _settle();
    await store.refresh();
    expect(held(), {'ling': 2, 'orm': 1});
  });

  test('what is not valid beside features that are is skipped', () async {
    redis.set(_shaKey, 'other');
    redis.set(
      _featuresKey,
      jsonEncode([<String, Object?>{}, null, _feature('ling', 1).toJson()]),
    );
    await store.attach(target());
    expect(held(), {'ling': 1});
  });

  // feature-store.yaml redis_store.attach.on_error.never_filled; conformance
  // store-never-filled
  group('a store that has never had features, the write of whose first set '
      'was given up,', () {
    final set = [_feature('tofu', 1), _feature('juad', 1), _feature('uni', 1)];

    Future<void> givenUp() async {
      await store.attach(target());
      redis.failSetAll = true;
      repo.notify(SSEResultState.features, set);
      await _settle();
      await expectLater(store.refresh(), throwsStateError);
      expect(redis.data, isEmpty);
    }

    test('has it as it is by the time a refresh can write it', () async {
      await givenUp();
      repo.notify(SSEResultState.feature, _feature('tofu', 2));
      repo.notify(SSEResultState.deleteFeature, _feature('uni', 1));
      await _settle();
      await expectLater(store.refresh(), throwsStateError);
      expect(redis.data, isEmpty);

      redis.failSetAll = false;
      await store.refresh();
      expect(
        {for (final f in stored()) f.id: f.version},
        {'tofu': 2, 'juad': 1},
      );

      // it has had features now: only an update writes them again
      redis.data.clear();
      await store.refresh();
      expect(redis.data, isEmpty);
    });

    test('is not written if another process has stored features', () async {
      await givenUp();
      redis.failSetAll = false;
      external([_feature('tofu', 3), _feature('fiona', 1)]);
      final before = {...redis.data};
      final writes = redis.setAllCalls;
      await store.refresh();
      await store.refresh();
      expect(redis.data, before);
      expect(redis.setAllCalls, writes);
      expect(
        {for (final f in repo.featureStates) f.id: f.version},
        {'tofu': 3, 'juad': 1, 'uni': 1, 'fiona': 1},
      );
      redis.data.clear();
      await store.refresh();
      expect(redis.data, isEmpty);
    });

    test('is merged with features stored as it is written', () async {
      await givenUp();
      redis.failSetAll = false;
      redis.beforeExec = () {
        redis.beforeExec = null;
        external([_feature('tofu', 3), _feature('fiona', 1)]);
      };
      await store.refresh();
      expect(
        {for (final f in stored()) f.id: f.version},
        {'tofu': 3, 'juad': 1, 'uni': 1, 'fiona': 1},
      );
    });

    for (final seenBy in ['the first', 'an update after it', 'a deletion']) {
      test('is not written once $seenBy has read features there, though it '
          'failed', () async {
        if (seenBy == 'the first') {
          await store.attach(target());
          redis.failSetAll = true;
          external([_feature('fiona', 1)]);
          repo.notify(SSEResultState.features, set);
        } else {
          await givenUp();
          external([_feature('fiona', 1)]);
          seenBy == 'a deletion'
              ? repo.notify(SSEResultState.deleteFeature, _feature('uni', 1))
              : repo.notify(SSEResultState.feature, _feature('tofu', 2));
        }
        await _settle();
        redis.data.clear();
        redis.failSetAll = false;
        await store.refresh();
        expect(redis.data, isEmpty);
      });
    }

    test('is not written once an empty set has been read there', () async {
      await givenUp();
      external([]);
      repo.notify(SSEResultState.feature, _feature('tofu', 2));
      await _settle();
      redis.data.clear();
      redis.failSetAll = false;
      await store.refresh();
      expect(redis.data, isEmpty);
    });

    for (final next in ['an update', 'a deletion', 'a full set']) {
      test('is written by $next with what a failed write read there, though '
          'it is emptied since', () async {
        await givenUp();
        external([
          _feature('tofu', 3),
          _feature('fiona', 1),
          _feature('chago', 1),
        ]);
        repo.notify(SSEResultState.feature, _feature('juad', 2));
        repo.notify(SSEResultState.deleteFeature, _feature('chago', 1));
        await _settle();
        redis.data.clear();
        redis.failSetAll = false;
        await store.refresh();
        expect(redis.data, isEmpty);
        final expected = {'tofu': 3, 'juad': 2, 'uni': 1, 'fiona': 1};
        switch (next) {
          case 'an update':
            repo.notify(SSEResultState.feature, _feature('uni', 2));
            expected['uni'] = 2;
          case 'a deletion':
            repo.notify(SSEResultState.deleteFeature, _feature('fiona', 1));
            expected.remove('fiona');
          default:
            repo.notify(SSEResultState.features, [
              _feature('tofu', 1),
              _feature('juad', 2),
              _feature('uni', 1),
            ]);
        }
        await _settle();
        expect({for (final f in stored()) f.id: f.version}, expected);
      });
    }

    test('sent while the store connects, is tried until it is written, though '
        'others were read there and lost', () async {
      redis
        ..hold()
        ..failSetAll = true;
      final attaching = store.attach(target());
      repo.notify(SSEResultState.features, set);
      await _settle();
      redis.release();
      await attaching;
      await _settle();
      external([_feature('fiona', 1)]);
      await expectLater(store.refresh(), throwsStateError);
      redis.data.clear();
      redis.failSetAll = false;
      await store.refresh();
      expect({
        for (final f in stored()) f.id,
      }, containsAll(['tofu', 'juad', 'uni']));
      redis.data.clear();
      await store.refresh();
      expect(redis.data, isEmpty);
    });

    for (final had in ['nothing', 'an older version']) {
      test(
        'is written with a lock that was given up too (Redis had $had)',
        () async {
          redis
            ..hold()
            ..failSetAll = true;
          if (had != 'nothing') external([_feature('tofu', 4)]);
          final attaching = store.attach(target());
          repo.notify(SSEResultState.features, [_feature('tofu', 5)]);
          await _settle();
          redis.release();
          await attaching;
          repo.notify(SSEResultState.feature, _feature('tofu', 5)..l = true);
          await _settle();
          redis.failSetAll = false;
          await store.refresh();
          expect(stored().single.l, true);
          expect(stored().single.version, 5);
          expect(repo.featureStates.single.l, true);
        },
      );
    }

    for (final failing in ['before it reads', 'as it writes', 'by another']) {
      test('sent while the store connects, keeps what another process then '
          'stores (given up $failing)', () async {
        final set = [_feature('ling', 1), _feature('orm', 1)];
        final tofu = _feature('tofu', 1);
        redis.hold();
        final attaching = store.attach(target());
        repo.notify(SSEResultState.features, set);
        await _settle();
        if (failing == 'before it reads') redis.failWatch = true;
        if (failing == 'as it writes') redis.failSetAll = true;
        if (failing == 'by another') {
          // (between two attempts of one write)
          redis.beforeExec = () {
            redis.beforeExec = null;
            external([tofu]);
          };
        }
        redis.release();
        await attaching;
        await _settle();
        if (failing != 'by another') {
          expect(redis.data, isEmpty);
          redis.failWatch = redis.failSetAll = false;
          external([...set, tofu]);
        }
        await store.refresh();
        await store.refresh();
        expect({for (final f in stored()) f.id}, {'ling', 'orm', 'tofu'});
        expect(
          {for (final f in repo.featureStates) f.id},
          {'ling', 'orm', 'tofu'},
        );
      });
    }

    test('stays empty with only a single feature', () async {
      await store.attach(target());
      redis.failSetAll = true;
      repo.notify(SSEResultState.feature, _feature('tofu', 1));
      await _settle();
      redis.failSetAll = false;
      await store.refresh();
      expect(redis.data, isEmpty);
    });
  });

  // feature-store.yaml redis_store.on_update.FeaturesReceived
  group('a full set whose feature changed without a new version', () {
    FeatureState changed(String what) => FeatureState(
      id: 'tofu',
      key: 'key-tofu',
      version: 5,
      type: what == 'type' ? FeatureValueType.JSON : FeatureValueType.STRING,
      value: 'mapo',
      l: what == 'lock',
      strategies: [
        if (what == 'strategy')
          FeatureRolloutStrategy(id: 's', value: 'silken', attributes: []),
      ],
    );
    for (final what in ['lock', 'type', 'strategy']) {
      for (final from in ['FeatureHub', 'Redis']) {
        test(
          '($what) replaces the one from $from that is remembered',
          () async {
            final before = [changed('nothing'), _feature('juad', 1)];
            if (from == 'Redis') external(before);
            await store.attach(target());
            if (from == 'FeatureHub') {
              repo.notify(SSEResultState.features, before);
              await _settle();
            }
            final now = changed(what);
            repo.notify(SSEResultState.features, [now, _feature('juad', 1)]);
            await _settle();

            // Redis is emptied, so what is remembered is written
            redis.data.clear();
            repo.notify(SSEResultState.feature, _feature('juad', 2));
            await _settle();
            expect(
              stored().firstWhere((f) => f.id == 'tofu').toJson(),
              now.toJson(),
            );

            // and is what a refresh gives the repository, with Redis's copy old
            external([changed('nothing'), _feature('juad', 3)]);
            await store.refresh();
            expect(repo.feature('key-juad').version, 3);
            expect(
              repo.featureStates.firstWhere((f) => f.id == 'tofu').toJson(),
              now.toJson(),
            );
          },
        );
      }
    }
  });

  group('read-only', () {
    late int loads;

    FeatureStoreTarget readOnly() =>
        FeatureStoreTarget(repository: repo, apiKey: _apiKey, readOnly: true);

    setUp(() {
      loads = 0;
      repo.rawFeatureUpdates.listen((u) {
        if (u.source == redisStoreSource) loads++;
      });
    });

    test('follows what another process adds, changes and removes', () async {
      external([_feature('ling', 1), _feature('orm', 1)]);
      await store.attach(readOnly());
      expect(store.connected, true);
      expect(held(), {'ling': 1, 'orm': 1});

      external([_feature('ling', 2), _feature('fiona', 1)]);
      await store.refresh();
      expect(held(), {'ling': 2, 'fiona': 1});

      await store.refresh();
      await _settle();
      expect(loads, 2, reason: 'an unchanged store notifies nothing');
    });

    // conformance: read-only-store-wins
    test("its features win over another store's, whatever the versions, and a "
        'feature made again is replaced', () async {
      external([_feature('ling', 7, key: 'chago', value: 'dog')]);
      repo.notify(SSEResultState.features, [
        _feature('ling', 9, key: 'chago', value: 'cat'),
      ], source: 'local-yaml-store');
      await store.attach(readOnly());
      expect(repo.getString('chago'), 'dog');

      external([_feature('orm', 1, key: 'chago', value: 'puppy')]);
      await store.refresh();
      expect(repo.getString('chago'), 'puppy');
      await _settle();
      expect(loads, 2);
    });

    test('refreshes at the interval given', () async {
      final timed = RedisFeatureStore(
        redis,
        refreshInterval: const Duration(milliseconds: 10),
      );
      await timed.attach(readOnly());
      external([_feature('ling', 1)]);
      await _settle();
      await _settle();
      expect(held(), {'ling': 1});
      await timed.close();
    });

    test('refreshes every 5 seconds by default, not 5 minutes', () async {
      final intervals = <Duration>[];
      Future<void> attach(FeatureStoreTarget target) => runZoned(
        () => RedisFeatureStore(redis).attach(target),
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, period, f) {
            intervals.add(period);
            return parent.createTimer(zone, Duration.zero, () {});
          },
        ),
      );
      await attach(readOnly());
      await attach(target());
      expect(intervals, const [Duration(seconds: 5), Duration(minutes: 5)]);
    });

    test('an empty stored set makes the repository ready', () async {
      external([]);
      await store.attach(readOnly());
      expect(repo.readyness, Readyness.Ready);
      expect(held(), isEmpty);
    });

    test('never writes, whatever the repository is given', () async {
      await store.attach(readOnly());
      repo.notify(SSEResultState.features, [_feature('ling', 1)]);
      repo.notify(SSEResultState.feature, _feature('orm', 1));
      repo.notify(SSEResultState.deleteFeature, _feature('ling', 1));
      await _settle();
      await store.refresh();
      expect(redis.data, isEmpty);

      external([_feature('tofu', 1)]);
      repo.notify(SSEResultState.feature, _feature('orm', 2));
      await store.refresh();
      expect(storedVersions(), {'tofu': 1});
      expect(redis.setAllCalls, 0);
      expect(redis.watchCalls, 0);
    });

    test('keeps the features when Redis fails or loses them', () async {
      external([_feature('ling', 1)]);
      await store.attach(readOnly());

      redis.failGet = true;
      await expectLater(store.refresh(), throwsStateError);
      expect(held(), {'ling': 1});
      redis.failGet = false;

      redis.data.clear();
      await store.refresh();
      expect(held(), {'ling': 1});

      redis.set(_shaKey, featuresSha([_feature('ling', 2)]));
      for (final unreadable in ['not json', '{}', 'null', '[1]', '[{}]']) {
        redis.set(_featuresKey, unreadable);
        await store.refresh();
        expect(held(), {'ling': 1}, reason: unreadable);
      }
      expect(repo.readyness, Readyness.Ready);

      // with the same SHA as when they could not be read
      external([_feature('ling', 2)]);
      await store.refresh();
      expect(held(), {'ling': 2});
    });

    test('refuses a server-evaluated key', () async {
      await store.attach(
        FeatureStoreTarget(
          repository: repo,
          apiKey: 'default/env-1/key',
          readOnly: true,
        ),
      );
      expect(store.connected, false);
    });
  });

  group('a reconnecting connection', () {
    test('opens another after a command fails', () async {
      final opened = <FakeRedis>[];
      final commands = ReconnectingRedisCommands(() async {
        opened.add(FakeRedis());
        return opened.last;
      });
      expect(opened, isEmpty);
      await commands.set('ling', 'orm');
      expect(await commands.get('ling'), 'orm');
      expect(opened, hasLength(1));

      opened.first.failGet = true;
      await expectLater(commands.get('ling'), throwsStateError);
      await commands.unwatch();
      expect(opened, hasLength(1), reason: 'nothing to unwatch');
      expect(opened.first.closed, true);
      expect(await commands.get('ling'), isNull);
      expect(opened, hasLength(2));
      await commands.close();
      expect(opened.last.closed, true);
      expect(await commands.get('ling'), isNull);
      expect(opened, hasLength(3), reason: 'used again: another is opened');
      await commands.close();
    });

    test('closed while connecting, it does not keep the connection', () async {
      final opening = Completer<RedisCommands>();
      final redis = FakeRedis();
      final commands = ReconnectingRedisCommands(() => opening.future);
      final read = expectLater(commands.get('ling'), throwsStateError);
      await commands.close();
      opening.complete(redis);
      await read;
      expect(redis.closed, true);
    });

    test('gives up on a command, or connection, that never answers', () async {
      var opens = 0;
      final redis = FakeRedis()..hold();
      final late = Completer<RedisCommands>();
      final commands = ReconnectingRedisCommands(
        () => ++opens == 1 ? late.future : Future.value(redis),
        timeout: const Duration(milliseconds: 10),
      );
      await expectLater(commands.get('ling'), throwsA(isA<TimeoutException>()));
      final unused = FakeRedis();
      late.complete(unused);
      await _settle();
      expect(unused.closed, true);

      await expectLater(commands.get('ling'), throwsA(isA<TimeoutException>()));
      expect(redis.closed, true);
      redis.release();
      await commands.get('ling');
      expect(opens, 3);
    });
  });
}
