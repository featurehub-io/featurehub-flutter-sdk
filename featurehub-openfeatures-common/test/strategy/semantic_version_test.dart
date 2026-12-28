// SEMANTIC_VERSION attributes: SemVer 2.0.0 precedence and node-semver
// ranges (featurehub-sdk-docs specs/rollout-strategies.yaml 2.0.0,
// matchers.SEMANTIC_VERSION and matcher_vectors).
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_common/src/strategy/semver.dart';
import 'package:test/test.dart';

typedef _C = RolloutStrategyAttributeConditional;

bool _match(_C conditional, List<dynamic> values, Object supplied) {
  final attr = FeatureRolloutStrategyAttribute(
    conditional: conditional,
    type: RolloutStrategyFieldType.SEMANTIC_VERSION,
    fieldName: 'ormkorn_app',
    values: values,
  );
  return const SemanticVersionMatcher().match(supplied, attr);
}

void main() {
  group('versions', () {
    test('a missing minor or patch is 0, with an optional v', () {
      expect(SemVer.tryParse('2'), SemVer.tryParse('2.0.0'));
      expect(SemVer.tryParse('v2.0'), SemVer.tryParse('2.0.0'));
    });

    test('anything else is not a version', () {
      for (final s in [
        '1.2.3.4',
        '01.2.3',
        '1.2.03',
        ' 1.2.3',
        '1.2.x',
        'x.y',
        '',
        '1.2-beta',
        'kwong',
      ]) {
        expect(SemVer.tryParse(s), isNull, reason: s);
      }
    });

    test('precedence: pre-releases, identifiers, build ignored', () {
      int cmp(String a, String b) =>
          SemVer.tryParse(a)!.compareTo(SemVer.tryParse(b)!);
      expect(cmp('1.2.3-beta', '1.2.3'), -1);
      expect(cmp('1.2.3-beta.2', '1.2.3-beta.10'), -1);
      expect(cmp('1.2.3-1', '1.2.3-alpha'), -1);
      expect(cmp('1.2.3-alpha', '1.2.3-alpha.1'), -1);
      expect(cmp('1.2.3+lingling', '1.2.3'), 0);
      expect(cmp('1.10.0', '1.9.0'), 1);
    });
  });

  group('ranges', () {
    bool sat(String v, String r) =>
        SemVerRange.tryParse(r)!.test(SemVer.tryParse(v)!);

    test('caret, tilde, x-ranges, hyphens and ||', () {
      expect(sat('1.9.9', '^1.2'), true);
      expect(sat('2.0.0', '^1.2'), false);
      expect(sat('0.2.5', '^0.2.3'), true);
      expect(sat('0.3.0', '^0.2.3'), false);
      expect(sat('1.2.9', '~1.2'), true);
      expect(sat('1.3.0', '~1.2'), false);
      expect(sat('1.5.0', '>=1.0.0 <2.0.0'), true);
      expect(sat('2.0.0', '>=1.0.0 <2.0.0'), false);
      expect(sat('2.3.4', '1.2.3 - 2.3.4'), true);
      expect(sat('2.3.5', '1.2.3 - 2.3.4'), false);
      expect(sat('2.3.9', '1.2 - 2.3'), true);
      expect(sat('3.1.0', '1.x || >=3.0.0'), true);
      expect(sat('2.0.0', '1.x || >=3.0.0'), false);
      expect(sat('1.2.7', '1.2.*'), true);
      expect(sat('7.0.0', '*'), true);
      expect(sat('1.3.0', '> 1.2'), true);
      expect(sat('1.2.9', '> 1.2'), false);
      expect(sat('1.2.9', '<=1.2'), true);
    });

    test('a pre-release only where a comparator names its release', () {
      expect(sat('1.2.3-beta.1', '^1.2.0'), false);
      expect(sat('1.2.3-beta.10', '>=1.2.3-beta.2'), true);
      expect(sat('2.0.0-rc.1', '>=1.2.3-beta.2'), false);
    });

    test('node-semver rejects these', () {
      for (final r in ['not a range', '1.2.3.4', '>=kwong', '^01.2']) {
        expect(SemVerRange.tryParse(r), isNull, reason: r);
      }
    });
  });

  // rollout-strategies.yaml matchers.matcher_vectors (SEMANTIC_VERSION)
  test('the specification\'s vectors', () {
    expect(_match(_C.EQUALS, ['1.2'], '1.2'), true);
    expect(_match(_C.EQUALS, ['2.0'], '2.0.0'), true);
    expect(_match(_C.EQUALS, ['1.2.3'], '1.2.3-beta'), false);
    expect(_match(_C.GREATER, ['1.2'], '1.2.3-beta'), true);
    expect(_match(_C.NOT_EQUALS, ['1.10.0', '1.2.0'], '1.10.0'), false);
    expect(_match(_C.NOT_EQUALS, ['1.2.3'], 'x.y'), false);
    expect(_match(_C.INCLUDES, ['^1.2.0'], '1.3.0'), true);
    expect(_match(_C.INCLUDES, ['^1.2.0'], '1.2.3-beta.1'), false);
    expect(_match(_C.INCLUDES, ['>=1.2.3-beta.2'], '1.2.3-beta.10'), true);
    expect(_match(_C.INCLUDES, ['1.2'], '1.2.3'), true);
    expect(_match(_C.EQUALS, ['1.2'], '1.2.3'), false);
    expect(_match(_C.EXCLUDES, ['1.x || >=3.0.0'], '2.0.0'), true);
    // build metadata is ignored, and an alternative that is any version makes
    // the whole range *, which has no pre-releases
    expect(_match(_C.INCLUDES, ['^1.2+build'], '1.3.0'), true);
    expect(_match(_C.INCLUDES, ['^1.2+build'], '2.0.0'), false);
    expect(_match(_C.INCLUDES, ['* || >=1.2.3-beta'], '1.2.3-beta'), false);
    expect(
      _match(_C.INCLUDES, ['>=0.0.0 || >=1.2.3-beta'], '1.2.3-beta'),
      false,
    );
    expect(_match(_C.INCLUDES, ['>=1.2.3-beta || ^3.0.0'], '1.2.3-beta'), true);
  });

  test('values that are not versions or ranges are ignored', () {
    expect(_match(_C.NOT_EQUALS, ['chago'], '1.2.3'), true);
    expect(_match(_C.EXCLUDES, ['not a range'], '1.2.3'), true);
    expect(_match(_C.INCLUDES, ['not a range', '1.x'], '1.2.3'), true);
    expect(_match(_C.REGEX, ['1'], '1.2.3'), false);
  });
}
