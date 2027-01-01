// Which updates change a feature (featurehub-protocol.yaml 1.13.1
// repository.update_rule and renamed_feature; conformance renamed-feature,
// renamed-feature-late-update, late-delete, strategies-only-change,
// id-only-change).
import 'dart:convert';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

Map<String, Object?> feature(
  String id,
  String key, {
  int version = 1,
  String? value,
  Object? strategies,
}) => {
  'id': id,
  'key': key,
  'version': version,
  'type': 'STRING',
  'value': value ?? 'from $id',
  'strategies': ?strategies,
};

List<Map<String, Object?>> strategy(String value, {String user = 'orm'}) => [
  {
    'id': 's1',
    'value': value,
    'attributes': [
      {
        'conditional': 'EQUALS',
        'fieldName': 'userkey',
        'type': 'STRING',
        'values': [user],
      },
    ],
  },
];

void main() {
  late ClientFeatureRepository repo;
  late List<List<String>> changes;
  late ProviderStateTracker tracker;
  setUp(() {
    repo = ClientFeatureRepository();
    changes = [];
  });
  tearDown(() async {
    await tracker.cancel();
    repo.shutdown();
  });

  void hold(
    List<Map<String, Object?>> features, {
    String source = featureHubEdgeSource,
  }) {
    repo.notify(SSEResultState.features, features, source: source);
    tracker = ProviderStateTracker(
      repo,
      onStale: (_) {},
      onFlagsChanged: (keys) => changes.add(keys..sort()),
    );
  }

  String? value(String key) => repo.getString(key);

  for (final full in [true, false]) {
    void send(Map<String, Object?> f) => full
        ? repo.notify(SSEResultState.features, [f])
        : repo.notify(SSEResultState.feature, f);

    group(full ? 'a full set' : 'a single feature', () {
      for (final version in [2, 1]) {
        for (final deletedAs in ['fiona', 'chago']) {
          test('renames a feature at version $version, then deleted by its id '
              'as $deletedAs', () async {
            // (the application asks for both first)
            final old = repo.feature('fiona');
            final renamed = repo.feature('chago');
            hold([feature('1', 'fiona')]);
            await pumpEventQueue();
            var olds = 0, news = 0;
            final subs = [
              old.featureUpdateStream.skip(1).listen((_) => olds++),
              renamed.featureUpdateStream.listen((_) => news++),
            ];
            await pumpEventQueue();

            send(feature('1', 'chago', version: version));
            await pumpEventQueue();
            expect(old.exists, false);
            expect(renamed.stringValue, 'from 1');
            expect([olds, news], [1, 1]);
            expect(changes, [
              ['chago', 'fiona'],
            ]);
            expect(repo.featureStates, hasLength(1));

            repo.notify(SSEResultState.deleteFeature, {
              'id': '1',
              'key': deletedAs,
            });
            expect([old.exists, renamed.exists], [false, false]);
            for (final s in subs) {
              await s.cancel();
            }
          });
        }
      }

      test('with other strategies at the same version replaces the feature '
          'held, once', () async {
        repo.clientContext.userKey('orm');
        hold([feature('1', 'tofu', strategies: strategy('juad'))]);
        expect(value('tofu'), 'juad');
        send(feature('1', 'tofu', strategies: strategy('isaan')));
        await pumpEventQueue();
        expect(value('tofu'), 'isaan');
        expect(changes, [
          ['tofu'],
        ]);
        // decoded afresh, it is the same
        send(
          jsonDecode(
                jsonEncode(feature('1', 'tofu', strategies: strategy('isaan'))),
              )
              as Map<String, Object?>,
        );
        await pumpEventQueue();
        expect(changes, hasLength(1));
      });

      test('with an attribute this SDK cannot read that differs replaces '
          'it', () async {
        Object unknown(String v) => [
          {
            'id': 's1',
            'value': 'juad',
            'attributes': [
              {
                'conditional': v,
                'fieldName': 'userkey',
                'type': 'STRING',
                'values': ['orm'],
              },
            ],
          },
        ];
        hold([feature('1', 'tofu', strategies: unknown('NEW_ONE'))]);
        send(feature('1', 'tofu', strategies: unknown('NEW_ONE')));
        await pumpEventQueue();
        expect(changes, isEmpty);
        send(feature('1', 'tofu', strategies: unknown('NEW_TWO')));
        await pumpEventQueue();
        expect(changes, hasLength(1));
      });

      test('no strategies and an empty list of them are the same', () async {
        hold([feature('1', 'tofu')]);
        send(feature('1', 'tofu', strategies: <Object>[]));
        await pumpEventQueue();
        expect(changes, isEmpty);
      });
    });
  }

  test('a late single update from before a rename changes nothing', () async {
    final old = repo.feature('fiona');
    hold([feature('1', 'chago', version: 2)]);
    repo.notify(SSEResultState.feature, feature('1', 'fiona'));
    await pumpEventQueue();
    expect(old.exists, false);
    expect(value('chago'), 'from 1');
    expect(changes, isEmpty);
  });

  test('a full set from the source is applied whatever the keys and versions '
      'were; an older one from a store is not', () {
    hold([feature('1', 'chago', version: 5)]);
    repo.notify(SSEResultState.features, [
      feature('1', 'fiona'),
    ], source: 'a-store');
    expect([value('chago'), value('fiona')], ['from 1', null]);
    repo.notify(SSEResultState.features, [feature('1', 'fiona')]);
    expect([value('chago'), value('fiona')], [null, 'from 1']);
  });

  for (final caught in [false, true]) {
    for (final full in [true, false]) {
      test('a store\'s copy from before a rename or a change of type does not '
          'undo it (${full ? 'a full set' : 'a single feature'}'
          '${caught ? ', caught' : ''})', () async {
        hold([feature('1', 'fiona'), feature('2', 'tofu')]);
        repo.catchAndReleaseMode = caught;
        repo.notify(SSEResultState.features, [
          feature('1', 'chago'),
          {...feature('2', 'tofu'), 'type': 'JSON'},
        ]);
        final stored = [
          feature('1', 'fiona'),
          feature('2', 'tofu'),
          if (full) feature('3', 'juad'),
        ];
        if (full) {
          repo.notify(SSEResultState.features, stored, source: 'a-store');
        } else {
          for (final f in stored) {
            repo.notify(SSEResultState.feature, f, source: 'a-store');
          }
        }
        await repo.release();
        expect([value('fiona'), value('chago')], [null, 'from 1']);
        expect(repo.feature('tofu').type, FeatureValueType.JSON);
        expect(value('juad'), full ? 'from 3' : null);
        // a newer one is applied
        repo.notify(
          SSEResultState.feature,
          feature('1', 'fiona', version: 2),
          source: 'a-store',
        );
        await repo.release();
        expect([value('fiona'), value('chago')], ['from 1', null]);
      });
    }
  }

  for (final caught in [false, true]) {
    // conformance renamed-feature-store
    test('older copies in a store, under any keys and in any order, change '
        'nothing${caught ? ', with catch and release' : ''}', () async {
      hold([]);
      const held = ['fiona', 'chago', 'tofu'];
      const stored = [...held, 'uni'];
      const orders = [
        [0, 1, 2],
        [0, 2, 1],
        [1, 0, 2],
        [1, 2, 0],
        [2, 0, 1],
        [2, 1, 0],
      ];
      for (var n = 0; n < 64 * 27; n++) {
        final keys = [
          for (final i in [1, 4, 16]) stored[n ~/ i % 4],
        ];
        final older = [
          for (final i in [64, 192, 576]) n ~/ i % 3,
        ];
        // (one with the key held is the one held)
        if ([0, 1, 2].any((i) => keys[i] == held[i] && older[i] > 0)) continue;
        for (final order in orders) {
          final other = ClientFeatureRepository();
          other
            ..notify(SSEResultState.features, [
              for (var i = 0; i < 3; i++)
                feature('$i', held[i], version: 5 + i),
            ])
            ..catchAndReleaseMode = caught;
          var told = 0;
          other.featuresChangedStream.listen((_) => told++);
          other.notify(SSEResultState.features, [
            for (final i in order)
              feature('$i', keys[i], version: 5 + i - older[i]),
          ], source: 'a-store');
          await other.release();
          await Future<void>.value();
          expect(
            {for (final f in other.featureStates) f.id: (f.key, f.version)},
            {for (var i = 0; i < 3; i++) '$i': (held[i], 5 + i)},
            reason: 'stored under $keys, $older older, order $order',
          );
          expect(told, 0);
          other.shutdown();
        }
      }
    });

    // repository.out_of_date_store.key_held_twice
    for (final reversed in [false, true]) {
      test('a store with a key twice, one of them out of date: the other is '
          'used${reversed ? ', in the other order' : ''}'
          '${caught ? ', with catch and release' : ''}', () async {
        hold([feature('1', 'fiona'), feature('2', 'chago')]);
        repo.catchAndReleaseMode = caught;
        final stored = [
          feature('1', 'fiona', version: 2, value: 'newer'),
          feature('2', 'fiona'),
        ];
        repo.notify(
          SSEResultState.features,
          reversed ? stored.reversed.toList() : stored,
          source: 'a-store',
        );
        await repo.release();
        expect([value('fiona'), value('chago')], ['newer', 'from 2']);
      });

      // repository.out_of_date_store.key_in_use
      test('a renamed feature keeps its key when a store\'s copy is older'
          '${reversed ? ', in the other order' : ''}'
          '${caught ? ', with catch and release' : ''}', () async {
        hold([feature('1', 'chago', version: 2)]);
        repo.catchAndReleaseMode = caught;
        final stored = [
          feature('1', 'fiona'),
          feature('2', 'chago', version: 5),
        ];
        repo.notify(
          SSEResultState.features,
          reversed ? stored.reversed.toList() : stored,
          source: 'a-store',
        );
        await repo.release();
        expect([value('fiona'), value('chago')], [null, 'from 1']);
      });
    }
  }

  for (final version in [1, 2]) {
    for (var order = 0; order < 6; order++) {
      test(
        'two features, one at version $version, with a key that is in use keep '
        'their own (order $order)',
        () {
          hold([
            feature('1', 'chago', version: 2),
            feature('2', 'juad'),
            feature('3', 'fiona'),
          ]);
          final left = [
            feature('1', 'uni'),
            feature('2', 'chago', version: 2, value: 'newer'),
            feature('3', 'chago', version: version, value: 'newer'),
          ];
          repo.notify(SSEResultState.features, [
            left.removeAt(order ~/ 2),
            left.removeAt(order % 2),
            left.single,
          ], source: 'a-store');
          expect(
            [
              for (final k in ['chago', 'juad', 'fiona', 'uni']) value(k),
            ],
            ['from 1', 'from 2', 'from 3', null],
          );
        },
      );
    }
  }

  for (final reversed in [false, true]) {
    test('a feature whose newer copy has a key that is in use keeps its own'
        '${reversed ? ', in the other order' : ''}', () {
      hold([feature('1', 'chago', version: 2), feature('2', 'juad')]);
      final stored = [
        feature('1', 'uni'),
        feature('2', 'chago', version: 2, value: 'newer'),
      ];
      repo.notify(
        SSEResultState.features,
        reversed ? stored.reversed.toList() : stored,
        source: 'a-store',
      );
      expect(
        [value('chago'), value('juad'), value('uni')],
        ['from 1', 'from 2', null],
      );
    });
  }

  for (final caught in [false, true]) {
    for (final version in [1, 5]) {
      for (final last in ['1', '2']) {
        test('a renamed feature keeps its key when a store still has a deleted '
            'one with it (version $version, id $last last'
            '${caught ? ', caught' : ''})', () async {
          hold([feature('1', 'fiona'), feature('2', 'chago')]);
          repo.catchAndReleaseMode = caught;
          repo.notify(SSEResultState.features, [feature('1', 'chago')]);
          final stored = [
            feature('1', 'fiona'),
            feature('2', 'chago', version: version),
          ];
          repo.notify(
            SSEResultState.features,
            last == '2' ? stored : stored.reversed.toList(),
            source: 'a-store',
          );
          await repo.release();
          expect([value('fiona'), value('chago')], [null, 'from 1']);
        });
      }
    }
  }

  test(
    'a feature made again replaces one whose type a store has out of date',
    () {
      hold([feature('1', 'fiona')]);
      repo.notify(SSEResultState.features, [
        {...feature('1', 'fiona'), 'type': 'JSON'},
      ]);
      repo.notify(SSEResultState.features, [
        feature('1', 'fiona'),
        feature('2', 'fiona'),
      ], source: 'a-store');
      expect(value('fiona'), 'from 2');
    },
  );

  // (a change of context is one user's own attributes changing, here their
  // plan: another user always has a provider of their own)
  test('after a change of context, a store\'s features for the new one are not '
      'replaced by those held for the last', () {
    hold([feature('1', 'chago', value: 'on the basic plan')]);
    repo.contextChanging();
    repo.notify(SSEResultState.features, [
      feature('1', 'fiona', value: 'on the premium plan'),
    ], source: 'a-store');
    expect([value('fiona'), value('chago')], ['on the premium plan', null]);
    // nor, until FeatureHub has sent the new context's, by the store's own
    repo.notify(SSEResultState.features, [
      feature('1', 'chago', value: 'on the premium plan'),
    ], source: 'a-store');
    expect([value('fiona'), value('chago')], [null, 'on the premium plan']);
  });

  for (final reversed in [false, true]) {
    test('a store\'s rename that is rejected does not leave its old key to '
        'another${reversed ? ', in the other order' : ''}', () {
      hold([
        feature('1', 'ling', version: 3),
        feature('2', 'orm', version: 9),
        feature('3', 'uni'),
      ]);
      final stored = [
        feature('1', 'orm', version: 4),
        feature('3', 'ling', version: 2),
      ];
      repo.notify(
        SSEResultState.features,
        reversed ? stored.reversed.toList() : stored,
        source: 'a-store',
      );
      expect(
        [value('ling'), value('orm'), value('uni')],
        ['from 1', 'from 2', 'from 3'],
      );
    });
  }

  for (final caught in [false, true]) {
    for (final source in [featureHubEdgeSource, 'a-store']) {
      test('the first full set after a change of context replaces what is '
          'held, whatever the versions, from $source'
          '${caught ? ', with catch and release' : ''}', () async {
        hold([
          feature('1', 'chago', version: 5, value: 'on the basic plan'),
          feature('2', 'tofu', version: 5, value: 'on the basic plan'),
        ]);
        repo.catchAndReleaseMode = caught;
        repo.contextChanging();
        repo.notify(SSEResultState.features, [
          feature('1', 'chago', version: 4, value: 'on the premium plan'),
          feature('3', 'tofu', value: 'on the premium plan'),
        ], source: source);
        expect(
          [value('chago'), value('tofu')],
          ['on the premium plan', 'on the premium plan'],
        );
        // only the first: an older version in the next is out of date
        repo.notify(SSEResultState.features, [
          feature('1', 'chago', version: 3, value: 'old'),
          feature('3', 'tofu', value: 'on the premium plan'),
        ], source: source);
        await repo.release();
        expect(value('chago'), 'on the premium plan');
      });
    }
  }

  test('before FeatureHub has sent a full set, a store\'s rename is applied, '
      'and always from the only source', () {
    hold([]);
    final other = ClientFeatureRepository();
    addTearDown(other.shutdown);
    for (final key in ['fiona', 'chago']) {
      other.notify(SSEResultState.features, [
        feature('1', key),
      ], source: 'a-store');
    }
    expect(
      [other.getString('fiona'), other.getString('chago')],
      [null, 'from 1'],
    );
    other
      ..notify(SSEResultState.features, [feature('1', 'chago')])
      ..notify(
        SSEResultState.features,
        [feature('1', 'fiona')],
        source: 'a-store',
        replace: true,
      );
    expect(other.getString('fiona'), 'from 1');
  });

  test('a new key held by another feature: the update rule applies to that '
      'one too', () {
    hold([feature('1', 'fiona'), feature('2', 'chago', version: 5)]);
    repo.notify(SSEResultState.feature, feature('1', 'chago', version: 2));
    expect([value('fiona'), value('chago')], ['from 1', 'from 2']);
    repo.notify(SSEResultState.feature, feature('1', 'chago', version: 6));
    expect([value('fiona'), value('chago')], [null, 'from 1']);
  });

  for (final source in [featureHubEdgeSource, 'a-store']) {
    test('two features swap keys, in a full set from $source', () async {
      hold([
        feature('1', 'fiona'),
        feature('2', 'chago', version: 5),
        feature('3', 'tofu'),
      ], source: source);
      repo.notify(SSEResultState.features, [
        feature('1', 'chago'),
        feature('2', 'fiona', version: 5),
        feature('3', 'tofu'),
      ], source: source);
      await pumpEventQueue();
      expect(
        [value('fiona'), value('chago'), value('tofu')],
        ['from 2', 'from 1', 'from 3'],
      );
      expect(changes, [
        ['chago', 'fiona'],
      ]);
    });
  }

  test('the old key is given to a new feature in the same set', () {
    hold([feature('1', 'fiona', version: 4)]);
    repo.notify(SSEResultState.features, [
      feature('9', 'fiona'),
      feature('1', 'chago', version: 4),
    ]);
    expect([value('fiona'), value('chago')], ['from 9', 'from 1']);
  });

  for (final full in [true, false]) {
    test('catch and release holds back a rename, by '
        '${full ? 'a full set' : 'a single feature'}', () async {
      hold([feature('1', 'fiona'), feature('2', 'tofu')]);
      repo.catchAndReleaseMode = true;
      full
          ? repo.notify(SSEResultState.features, [
              feature('1', 'chago', version: 2),
              feature('2', 'tofu'),
            ])
          : repo.notify(
              SSEResultState.feature,
              feature('1', 'chago', version: 2),
            );
      // late, from before it
      repo.notify(SSEResultState.feature, feature('1', 'fiona'));
      expect([value('fiona'), value('chago')], ['from 1', null]);
      await repo.release();
      expect(
        [value('fiona'), value('chago'), value('tofu')],
        [null, 'from 1', 'from 2'],
      );
    });
  }

  test('catch and release: a rename held back, then deleted by its id under '
      'the old key', () async {
    hold([feature('1', 'fiona')]);
    repo.catchAndReleaseMode = true;
    repo.notify(SSEResultState.feature, feature('1', 'chago'));
    repo.notify(SSEResultState.deleteFeature, {'id': '1', 'key': 'fiona'});
    await repo.release();
    expect([value('fiona'), value('chago')], [null, null]);
  });

  group('a late delete of a feature leaves one made again with its key,', () {
    for (final (name, gone) in <(String, void Function())>[
      (
        'the old one having been deleted',
        () => repo.notify(SSEResultState.deleteFeature, {
          'id': '1',
          'key': 'ling-orm',
        }),
      ),
      (
        'left out of a full set',
        () => repo.notify(SSEResultState.features, <Object>[]),
      ),
      ('or replaced', () {}),
    ]) {
      test(name, () {
        hold([feature('1', 'ling-orm')]);
        gone();
        repo.notify(SSEResultState.feature, feature('2', 'ling-orm'));
        expect(value('ling-orm'), 'from 2');
        repo.notify(SSEResultState.deleteFeature, {
          'id': '1',
          'key': 'ling-orm',
        });
        expect(value('ling-orm'), 'from 2');
        repo.notify(SSEResultState.deleteFeature, {
          'id': '2',
          'key': 'ling-orm',
        });
        expect(value('ling-orm'), null);
      });
    }
  });

  test('only the id changing gives a rollout another value, and is told to '
      'its listeners', () async {
    Map<String, Object?> rollout(String id) => feature(
      id,
      'ling-orm',
      value: 'off',
      strategies: [
        {'id': 's1', 'value': 'on', 'percentage': 500000},
      ],
    );
    String valueFor(String id, String user) {
      final r = ClientFeatureRepository()
        ..clientContext.userKey(user)
        ..notify(SSEResultState.features, [rollout(id)]);
      final v = r.getString('ling-orm')!;
      r.shutdown();
      return v;
    }

    final user = [
      for (var i = 0; i < 100; i++) 'orm$i',
    ].firstWhere((u) => valueFor('1', u) != valueFor('2', u));
    repo.clientContext.userKey(user);
    hold([rollout('1')]);
    final seen = <String?>[];
    final sub = repo
        .feature('ling-orm')
        .featureUpdateStream
        .listen((f) => seen.add(f.stringValue));
    await pumpEventQueue();
    seen.clear();
    repo.notify(SSEResultState.features, [rollout('2')]);
    await pumpEventQueue();
    expect(seen, [valueFor('2', user)]);
    expect(changes, [
      ['ling-orm'],
    ]);
    await sub.cancel();
  });
}
