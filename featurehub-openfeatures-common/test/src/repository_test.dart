import 'dart:async';
import 'dart:convert';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub.dart';
import 'package:test/test.dart';

void main() {
  late ClientFeatureRepository repo;

  setUp(() {
    repo = ClientFeatureRepository();
  });

  dynamic initialFeatures({
    int version = 1,
    FeatureValueType type = FeatureValueType.BOOLEAN,
    dynamic value = false,
  }) {
    return LocalApiClient.serialize([
      FeatureState(
        id: '1',
        key: '1',
        type: type,
        version: version,
        value: value,
      ),
    ]);
  }

  test('Readyness should fire when features appear', () {
    final sub = repo.readynessStream;

    repo.notify(SSEResultState.features, initialFeatures());

    expect(sub, emits(Readyness.Ready));
  });

  test('Failure in the stream should indicate failure', () {
    final sub = repo.readynessStream;
    repo.notify(SSEResultState.failure, null);
    expect(sub, emits(Readyness.Failed));
  });

  test(
    'Sending new versions of features into the  repository will trigger new features hook',
    () async {
      repo.notify(SSEResultState.features, initialFeatures());
      // ignore: unawaited_futures
      expectLater(repo.newFeatureStateAvailableStream, emits(repo));
      repo.notify(SSEResultState.features, initialFeatures(version: 2));
    },
  );

  test('non existent keys dont exist', () {
    repo.notify(SSEResultState.features, initialFeatures());
    expect(repo.exists('fred'), equals(false));
  });

  test('boolean values work as expected', () {
    repo.notify(SSEResultState.features, initialFeatures(value: true));
    expect(repo.getFlag('1'), equals(true));
    expect(repo.exists('1'), equals(true));
  });

  test('number values work as expected', () {
    repo.notify(
      SSEResultState.features,
      initialFeatures(value: 26.3, type: FeatureValueType.NUMBER),
    );
    expect(repo.getNumber('1'), equals(26.3));
    expect(repo.getString('1'), isNull);
    expect(repo.getFlag('1'), isNull);
    expect(repo.exists('1'), equals(true));
  });

  test(
    'string values work as expected and they support international character sets',
    () {
      repo.notify(
        SSEResultState.features,
        initialFeatures(value: 'друг Тима', type: FeatureValueType.STRING),
      );
      expect(repo.getString('1'), equals('друг Тима'));
      expect(repo.getNumber('1'), isNull);
      expect(repo.getFlag('1'), isNull);
      expect(repo.exists('1'), equals(true));
    },
  );

  test('json values work as expected', () {
    repo.notify(
      SSEResultState.features,
      initialFeatures(value: '{"a":"b"}', type: FeatureValueType.JSON),
    );
    expect(repo.getJson('1'), equals({'a': 'b'}));
    expect(repo.getNumber('1'), isNull);
    expect(repo.getFlag('1'), isNull);
    expect(repo.getString('1'), '{"a":"b"}');
    expect(repo.exists('1'), equals(true));
  });

  test(
    "Sending the same features into the repository won't trigger the new features hook ",
    () {
      repo.notify(SSEResultState.features, initialFeatures());
      // can't actually test this, it times out, which is actually correct
      expectLater(
        repo.newFeatureStateAvailableStream,
        neverEmits(repo),
        skip: true,
      );
      repo.notify(SSEResultState.features, initialFeatures());
    },
  );

  test(
    "Listening for a feature that doesn't exist and then filling in features triggers stream",
    () {
      final sub = repo.getFeatureState('1').featureUpdateStream;
      sub.listen(expectAsync1((h) => expect(h.booleanValue, equals(false))));
      repo.notify(SSEResultState.features, initialFeatures());
    },
  );

  test('Listen for string value works as expected', () {
    final sub = repo.getFeatureState('1').featureUpdateStream;
    sub.listen(
      expectAsync1((h) {
        expect(h.booleanValue, isNull);
        expect(h.stringValue, equals('wopchick'));
      }),
    );
    repo.notify(
      SSEResultState.features,
      initialFeatures(type: FeatureValueType.STRING, value: 'wopchick'),
    );
  });

  test('Listen for number value works as expected', () {
    final sub = repo.getFeatureState('1').featureUpdateStream;
    sub.listen(
      expectAsync1((h) {
        expect(h.booleanValue, isNull);
        expect(h.stringValue, isNull);
        expect(h.numberValue, equals(11.4));
      }),
    );
    repo.notify(
      SSEResultState.features,
      initialFeatures(type: FeatureValueType.NUMBER, value: 11.4),
    );
  });

  test('Listen for json value works as expected', () {
    final sub = repo.getFeatureState('1').featureUpdateStream;
    final json = {'fish': 'hello'};
    sub.listen(
      expectAsync1((h) {
        expect(h.booleanValue, isNull);
        expect(h.stringValue, equals(jsonEncode(json)));
        expect(h.numberValue, isNull);
        expect(h.jsonValue, equals(json));
      }),
    );
    repo.notify(
      SSEResultState.features,
      initialFeatures(type: FeatureValueType.JSON, value: jsonEncode(json)),
    );
  });

  test('Features trigger only on change', () {
    final sub = repo.getFeatureState('1').featureUpdateStream;
    // should emit twice and shut down, even if we filled with features three times
    expectLater(
      sub,
      emitsInOrder([emits(anything), emits(anything), emitsDone]),
    );
    repo.notify(SSEResultState.features, initialFeatures());
    repo.notify(SSEResultState.features, initialFeatures());
    repo.notify(
      SSEResultState.features,
      initialFeatures(version: 2, value: true),
    );
    repo.shutdown();
  });

  test(
    'A feature will trigger a change on change of value with the same version to support server side strategies',
    () {
      final sub = repo.getFeatureState('1').featureUpdateStream;
      // should emit twice and shut down, even if we filled with features three times
      expectLater(
        sub,
        emitsInOrder([emits(anything), emits(anything), emitsDone]),
      );
      repo.notify(SSEResultState.features, initialFeatures());
      repo.notify(
        SSEResultState.features,
        initialFeatures(version: 1, value: true),
      );
      repo.shutdown();
    },
  );

  test('Features and then feature trigger change', () {
    final sub = repo.getFeatureState('1').featureUpdateStream;
    // should emit twice and shut down, even if we filled with features three times
    expectLater(
      sub,
      emitsInOrder([emits(anything), emits(anything), emitsDone]),
    );
    repo.notify(SSEResultState.features, initialFeatures());
    final data = FeatureState(
      id: '1',
      version: 2,
      key: '1',
      value: true,
      type: FeatureValueType.BOOLEAN,
    );
    repo.notify(SSEResultState.feature, data.toJson());
    expect(repo.getFeatureState('1').exists, equals(true));
    repo.shutdown();
  });

  test('New feature value with no state change doesnt trigger change', () {
    final sub = repo.getFeatureState('1').featureUpdateStream;
    // should emit twice and shut down, even if we filled with features three times
    expectLater(sub, emitsInOrder([emits(anything), emitsDone]));
    repo.notify(SSEResultState.features, initialFeatures());
    final data = FeatureState(
      id: '1',
      version: 2,
      key: '1',
      value: false,
      type: FeatureValueType.BOOLEAN,
    );
    repo.notify(SSEResultState.feature, data.toJson());
    repo.shutdown();
  });

  test('Null value indicates exists is false', () {
    repo.notify(SSEResultState.features, initialFeatures(value: null));
    expect(repo.getFeatureState('1').exists, equals(false));
  });

  test(
    'Getting a copy and then changing value of feature does not change copy',
    () {
      repo.notify(SSEResultState.features, initialFeatures());
      final copy = repo.getFeatureState('1').copy();
      final data = FeatureState(
        id: '1',
        version: 2,
        key: '1',
        value: true,
        type: FeatureValueType.BOOLEAN,
      );
      repo.notify(SSEResultState.feature, data.toJson());
      expect(copy.booleanValue, equals(false));
      expect(repo.getFeatureState('1').booleanValue, equals(true));
    },
  );

  test('A bye leaves the repository ready, and broadcasts nothing', () {
    final sub = repo.readynessStream;
    expectLater(
      sub,
      emitsInOrder([
        emits(Readyness.NotReady),
        emits(Readyness.Ready),
        emitsDone,
      ]),
    );
    repo.notify(SSEResultState.features, initialFeatures());
    repo.notify(SSEResultState.bye, null);
    expect(repo.readyness, Readyness.Ready);
    repo.shutdown();
    scheduleMicrotask(() {}); // one for each state
    scheduleMicrotask(() {});
  });

  test(
    'We get initial events for features but once catch and release is enabled, it stops until we release.',
    () async {
      final sub = repo.newFeatureStateAvailableStream;
      expect(repo.readyness, equals(Readyness.NotReady));
      repo.notify(SSEResultState.features, initialFeatures());
      expect(repo.readyness, equals(Readyness.Ready));
      repo.catchAndReleaseMode = true;
      // ignore: unawaited_futures
      expectLater(repo.catchAndReleaseMode, true);
      expect(repo.getFeatureState('1').booleanValue, equals(false));
      expectLater(sub, emits(repo)); // ignore: unawaited_futures
      repo.notify(
        SSEResultState.features,
        initialFeatures(version: 2, value: true),
      );
      // now update just the feature
      final data = FeatureState(
        id: '1',
        version: 3,
        key: '1',
        value: true,
        type: FeatureValueType.BOOLEAN,
      );

      repo.notify(SSEResultState.feature, data.toJson());

      expect(repo.getFeatureState('1').booleanValue, equals(false));
      expect(repo.getFlag('1'), equals(false));
      expect(repo.getFeatureState('1').type, equals(FeatureValueType.BOOLEAN));
      expect(repo.getFeatureState('1').version, equals(1));
      await repo.release();
      expect(repo.getFeatureState('1').booleanValue, equals(true));
      expect(repo.getFeatureState('1').version, equals(3));
      // but the repo is still in catch mode
      final data1 = FeatureState(
        id: '1',
        version: 4,
        key: '1',
        value: false,
        type: FeatureValueType.BOOLEAN,
      );

      repo.notify(SSEResultState.feature, data1.toJson());
      expect(repo.getFlag('1'), equals(true));
      expect(repo.getFeatureState('1').version, equals(3));
      // and now we release and turn off the release mode
      await repo.release(disableCatchAndRelease: true);
      expect(repo.catchAndReleaseMode, equals(false));
      expect(repo.getFlag('1'), equals(false));
      expect(repo.getFeatureState('1').version, equals(4));
      repo.shutdown();
    },
  );

  test('if we delete a feature it is no longer there', () {
    repo.notify(SSEResultState.features, initialFeatures());
    expect(repo.availableFeatures, contains('1'));
    expect(repo.getFeatureState('1').booleanValue, equals(false));
    expect(repo.getFeatureState('1').value, equals(false));
    final data = FeatureState(
      id: '1',
      version: 2,
      key: '1',
      value: true,
      type: FeatureValueType.BOOLEAN,
    );
    repo.notify(SSEResultState.deleteFeature, data.toJson());
    expect(repo.getFeatureState('1').exists, isFalse);
  });

  test('client context should encode correctly', () {
    // do twice to ensure we can set everything twice
    repo.clientContext
        .userKey('DJElif')
        .sessionKey('Hot Situations')
        .attr('source', 'youtube')
        .attr('city', 'istanbul')
        .attrs('musical styles', ['deep', 'psychedelic'])
        .platform(StrategyAttributePlatformName.ios)
        .device(StrategyAttributeDeviceName.desktop)
        .version('8.9.2')
        .country(StrategyAttributeCountryName.turkey)
        .build();
    repo.clientContext
        .userKey('DJElif')
        .sessionKey('Hot Situations')
        .attr('source', 'youtube')
        .attr('city', 'istanbul')
        .attrs('musical styles', ['deep', 'psychedelic'])
        .platform(StrategyAttributePlatformName.ios)
        .device(StrategyAttributeDeviceName.desktop)
        .version('8.9.2')
        .country(StrategyAttributeCountryName.turkey)
        .build();
    expect(
      repo.clientContext.generateHeader(),
      'city=istanbul,country=turkey,device=desktop,musical%20styles=deep%2Cpsychedelic,platform=ios,session=Hot%20Situations,source=youtube,userkey=DJElif,version=8.9.2',
    );
  });

  group('a full set of features', () {
    FeatureState flag(String key, {int version = 1, String? id}) =>
        FeatureState(
          id: id ?? 'id-$key',
          key: key,
          version: version,
          type: FeatureValueType.BOOLEAN,
          value: true,
        );

    test('removes features missing from it', () {
      final repo = ClientFeatureRepository();
      // e.g. from a store: 'gone' was deleted while offline
      repo.notify(SSEResultState.features, [
        flag('kept'),
        flag('gone'),
      ], source: 'a-store');
      final asked = repo.feature('asked-for-only');
      repo.notify(SSEResultState.features, [flag('kept')]);
      expect(repo.featureStates.map((f) => f.key), ['kept']);
      expect(repo.evaluate('gone').exists, false);
      // keys only asked for are kept
      expect(repo.feature('asked-for-only'), same(asked));
      repo.shutdown();
    });

    test('replaces a feature with a different id or type at the same '
        'version', () {
      final repo = ClientFeatureRepository();
      repo.notify(SSEResultState.features, [
        flag('f', version: 0, id: 'made-up'),
      ], source: 'a-store');
      repo.notify(SSEResultState.features, [flag('f', version: 0)]);
      expect(repo.evaluate('f').featureState?.id, 'id-f');
      repo.shutdown();
    });
  });

  group('a removed feature', () {
    FeatureState chago(int version, String value) => FeatureState(
      id: 'chago',
      key: 'chago',
      type: FeatureValueType.STRING,
      version: version,
      value: value,
    );
    FeatureState uni() => FeatureState(
      id: 'uni',
      key: 'uni',
      type: FeatureValueType.BOOLEAN,
      version: 1,
      value: true,
    );

    for (final (how, remove) in [
      (
        'missing from a full set',
        (ClientFeatureRepository r) =>
            r.notify(SSEResultState.features, [uni()]),
      ),
      (
        'deleted',
        (ClientFeatureRepository r) =>
            r.notify(SSEResultState.deleteFeature, chago(1, 'x').toJson()),
      ),
    ]) {
      test('$how: a holder already held no longer exists, and hears when it '
          'comes back', () async {
        repo.notify(SSEResultState.features, [chago(1, 'tofu'), uni()]);
        final holder = repo.feature('chago');
        final values = <Object?>[];
        final sub = holder.featureUpdateStream.listen(
          (h) => values.add(h.exists ? h.value : null),
        );
        await Future<void>.delayed(Duration.zero);

        remove(repo);
        await Future<void>.delayed(Duration.zero);
        expect(holder.exists, false);
        expect(holder.value, isNull);
        expect(repo.featureStates.map((f) => f.key), ['uni']);

        repo.notify(SSEResultState.feature, chago(2, 'char-siu').toJson());
        await Future<void>.delayed(Duration.zero);
        expect(holder.value, 'char-siu');
        expect(identical(repo.feature('chago'), holder), true);
        expect(values, ['tofu', null, 'char-siu']);
        await sub.cancel();
      });
    }

    test('a removed feature has no type, and can be copied', () async {
      repo.notify(SSEResultState.features, [chago(1, 'tofu'), uni()]);
      final holder = repo.feature('chago');
      expect(holder.type, FeatureValueType.STRING);
      final types = <FeatureValueType?>[];
      final sub = holder.featureUpdateStream.listen((h) => types.add(h.type));
      await Future<void>.delayed(Duration.zero);

      repo.notify(SSEResultState.features, [uni()]);
      await Future<void>.delayed(Duration.zero);
      expect(types, [FeatureValueType.STRING, null]);
      final copy = holder.copy();
      expect(copy.exists, false);
      expect(copy.value, isNull);
      expect(repo.feature('never-sent').type, isNull);
      expect(repo.feature('never-sent').copy().exists, false);
      await sub.cancel();
    });
  });
}
