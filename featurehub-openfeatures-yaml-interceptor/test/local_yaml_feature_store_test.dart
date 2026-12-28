import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_yaml_interceptor/featurehub_openfeatures_yaml_interceptor.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late String yamlFile;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('fh_yaml_store');
    yamlFile = '${dir.path}/features.yaml';
  });

  tearDown(() => dir.deleteSync(recursive: true));

  List<FeatureState> features(String content) {
    File(yamlFile).writeAsStringSync(content);
    return LocalYamlFeatureStore(
      filename: yamlFile,
    ).features(environmentId: 'env-1');
  }

  FeatureState feature(String content, String key) =>
      features(content).singleWhere((f) => f.key == key);

  group('the file', () {
    test('is otherwise named by FEATUREHUB_LOCAL_YAML', () {
      File(yamlFile).writeAsStringSync('flagValues:\n  a: true\n');
      final store = LocalYamlFeatureStore(
        environment: {'FEATUREHUB_LOCAL_YAML': yamlFile},
      );
      expect(store.path, yamlFile);
      expect(store.features().single.key, 'a');
    });

    test('gives no features when missing, empty or without flagValues', () {
      expect(
        LocalYamlFeatureStore(filename: '${dir.path}/missing.yaml').features(),
        isEmpty,
      );
      expect(features('otherKey: 1\n'), isEmpty);
      expect(features('flagValues: {}\n'), isEmpty);
    });
  });

  group('each feature', () {
    test('has the key, version 0, unlocked, in the environment', () {
      final f = feature('flagValues:\n  my-feature: true\n', 'my-feature');
      expect(f.key, 'my-feature');
      expect(f.version, 0);
      expect(f.l, false);
      expect(f.environmentId, 'env-1');
    });

    test('has the short SHA-256 of its key as its id, as in TypeScript', () {
      // computed with Node's crypto, as the TypeScript store does
      expect(
        feature('flagValues:\n  my-feature: true\n', 'my-feature').id,
        'fe6e9d24',
      );
      expect(LocalYamlFeatureStore.shortSha256('alpha'), '8ed3f6ad');
    });

    test('one per entry', () {
      expect(
        features(
          'flagValues:\n  a: 1\n  b: 2\n  c: 3\n',
        ).map((f) => f.key).toList(),
        ['a', 'b', 'c'],
      );
    });
  });

  group('types', () {
    test('booleans, also as strings in any case', () {
      for (final (yaml, value) in [
        ('true', true),
        ('false', false),
        ('"true"', true),
        ('"FALSE"', false),
        ('"True"', true),
      ]) {
        final f = feature('flagValues:\n  f: $yaml\n', 'f');
        expect(f.type, FeatureValueType.BOOLEAN, reason: yaml);
        expect(f.value, value, reason: yaml);
      }
    });

    test('null and strings, including numeric ones, are strings', () {
      final fs = features('flagValues:\n  z: ~\n  s: hello\n  n: "42"\n');
      expect(fs.map((f) => f.type), everyElement(FeatureValueType.STRING));
      expect(fs.map((f) => f.value), [null, 'hello', '42']);
    });

    test('numbers are numbers', () {
      final fs = features('flagValues:\n  i: 42\n  d: 3.14\n  m: -7\n');
      expect(fs.map((f) => f.type), everyElement(FeatureValueType.NUMBER));
      expect(fs.map((f) => f.value), [42, 3.14, -7]);
    });

    test('maps and lists are JSON', () {
      final fs = features(
        'flagValues:\n  o:\n    x:\n      y: 99\n  l:\n    - 1\n    - two\n'
        '    - true\n',
      );
      expect(fs.map((f) => f.type), everyElement(FeatureValueType.JSON));
      expect(jsonDecode(fs[0].value as String), {
        'x': {'y': 99},
      });
      expect(jsonDecode(fs[1].value as String), [1, 'two', true]);
    });
  });

  group('loading', () {
    late ClientFeatureRepository repo;

    setUp(() {
      File(yamlFile).writeAsStringSync(
        'flagValues:\n  enabled: true\n  count: 3\n  name: yaml\n',
      );
      repo = ClientFeatureRepository();
    });

    tearDown(() => repo.shutdown());

    test('fills a repository, which is then ready', () async {
      final updates = <RawFeatureUpdate>[];
      final sub = repo.rawFeatureUpdates.listen(updates.add);
      LocalYamlFeatureStore(filename: yamlFile).load(repo);
      expect(repo.readyness, Readyness.Ready);
      expect(repo.evaluate('enabled').value, true);
      expect(repo.evaluate('count').value, 3);
      expect(repo.feature('name').stringValue, 'yaml');
      await Future<void>.delayed(Duration.zero);
      expect(updates.single.source, localYamlStoreSource);
      await sub.cancel();
    });

    test('as a provider store, in the target environment', () async {
      final store = LocalYamlFeatureStore(filename: yamlFile);
      expect(store.connected, false);
      await store.attach(
        FeatureStoreTarget(
          repository: repo,
          host: 'http://edge',
          apiKey: 'default/env-9/key',
        ),
      );
      expect(store.connected, true);
      expect(repo.evaluate('enabled').featureState?.environmentId, 'env-9');
      await store.close();
      expect(store.connected, false);
    });
  });

  // featurehub-protocol.yaml conformance errors-in-logs
  group('a file that cannot be read is not quoted in the log:', () {
    for (final (name, content, line) in [
      ('an undefined alias', 'chago: *always-wonder', 1),
      (
        'the same key twice',
        'flagValues:\n  always-wonder: 1\n  always-wonder: 2',
        3,
      ),
      ('an unclosed quote', 'chago: "always-wonder', 1),
      ('an unknown tag', 'chago: !always-wonder 1', null),
      ('only text', 'always-wonder', null),
      ('text as the values', 'flagValues: always-wonder', null),
      ('not text', null, null),
    ]) {
      test(name, () async {
        final said = <String>[];
        final sub = Logger.root.onRecord.listen(
          (r) => said.add('${r.message} ${r.error ?? ''}'),
        );
        addTearDown(sub.cancel);
        if (content == null) {
          File(yamlFile).writeAsBytesSync([0xff, 0xfe, 0xfd]);
        } else {
          File(yamlFile).writeAsStringSync(content);
        }
        expect(LocalYamlFeatureStore(filename: yamlFile).features(), isEmpty);
        LocalYamlValueInterceptor(filename: yamlFile).close();
        expect(said.join(), isNot(contains('wonder')));
        if (line != null) expect(said.first, contains('line $line'));
      });
    }
  });

  test('the parser prints nothing of the file', () {
    final printed = <String>[];
    runZoned(
      () {
        for (final directive in ['%always-wonder 1', '%YAML 1.9']) {
          final read = features('$directive\n---\nflagValues:\n  tofu: mapo\n');
          expect(read.single.key, 'tofu');
        }
      },
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    expect(printed, isEmpty);
  });

  // feature-store.yaml yaml.store.after_featurehub; conformance
  // read-only-yaml-after-store
  test('loaded after a read-only shared store\'s features it is '
      'ignored', () async {
    File(
      yamlFile,
    ).writeAsStringSync('flagValues:\n  tofu: mapo\n  uni: true\n');
    final repo = ClientFeatureRepository();
    addTearDown(repo.shutdown);
    final store = LocalYamlFeatureStore(filename: yamlFile);
    // before the shared store's, they are used until those are loaded
    store.load(repo);
    expect(repo.getString('tofu'), 'mapo');
    void shared(int version) => repo.notify(
      SSEResultState.features,
      [
        FeatureState(
          id: LocalYamlFeatureStore.shortSha256('tofu'),
          key: 'tofu',
          version: version,
          type: FeatureValueType.STRING,
          value: 'fried',
        ),
      ],
      source: 'redis-store',
      replace: true,
    );
    shared(-1);
    await pumpEventQueue();
    var told = 0;
    repo.rawFeatureUpdates.listen((_) => told++);
    repo.featuresChangedStream.listen((_) => told++);
    store.load(repo);
    await pumpEventQueue();
    expect(told, 0);
    expect(repo.getString('tofu'), 'fried');
    expect(repo.feature('uni').exists, false);
  });

  // feature-store.yaml yaml.store.after_featurehub; conformance
  // yaml-after-featurehub
  group('loaded after FeatureHub has sent its features', () {
    late ClientFeatureRepository repo;
    late List<String> told;

    setUp(() async {
      File(yamlFile).writeAsStringSync(
        'flagValues:\n  tofu: from the file\n  juad: from the file\n',
      );
      repo = ClientFeatureRepository();
      addTearDown(repo.shutdown);
      told = [];
    });

    FeatureState sent(String key) => FeatureState(
      id: key,
      key: key,
      version: 3,
      type: FeatureValueType.STRING,
      value: 'from FeatureHub',
    );

    Future<void> follow() async {
      await pumpEventQueue();
      repo.rawFeatureUpdates.listen((_) => told.add('raw'));
      repo.featuresChangedStream.listen((_) => told.add('changed'));
      repo.newFeatureStateAvailableStream.listen((_) => told.add('new'));
      repo.readynessStream.skip(1).listen((r) => told.add('$r'));
      await pumpEventQueue();
    }

    Future<void> load({required bool attach}) async {
      final store = LocalYamlFeatureStore(filename: yamlFile);
      if (attach) {
        await store.attach(FeatureStoreTarget(repository: repo));
      } else {
        store.load(repo);
      }
      await pumpEventQueue();
    }

    for (final attach in [true, false]) {
      final how = attach ? 'attached' : 'loaded';
      test('it is ignored when $how', () async {
        repo.notify(SSEResultState.features, [sent('tofu'), sent('chago')]);
        await follow();
        await load(attach: attach);
        expect(repo.getString('tofu'), 'from FeatureHub');
        expect(repo.getString('chago'), 'from FeatureHub');
        expect(repo.evaluate('juad').exists, false);
        expect(told, isEmpty);
      });

      test("and while the user's new plan is awaited, when $how", () async {
        repo.notify(SSEResultState.features, [sent('tofu')]);
        repo.contextChanging();
        await follow();
        await load(attach: attach);
        expect(repo.readyness, Readyness.Stale);
        expect(repo.getString('tofu'), 'from FeatureHub');
        expect(told, isEmpty);
      });
    }

    test('it is used if FeatureHub has only failed', () async {
      repo.notify(SSEResultState.failure, null);
      await load(attach: true);
      expect(repo.getString('tofu'), 'from the file');
    });

    test('and for another environment, once the features are shut '
        'down', () async {
      repo.notify(SSEResultState.features, [sent('tofu')]);
      repo.shutdownFeatures();
      await load(attach: true);
      expect(repo.getString('tofu'), 'from the file');
    });
  });
}
