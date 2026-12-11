// A list in the context: elements that do not convert to the attribute's type
// are dropped, NOT_EQUALS and EXCLUDES need every element and the other
// conditionals any one (featurehub-sdk-docs specs/rollout-strategies.yaml
// algorithm.attributes_match, and matchers.BOOLEAN).
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

typedef _C = RolloutStrategyAttributeConditional;
typedef _T = RolloutStrategyFieldType;

bool _matches(_T type, _C conditional, List<dynamic> values, Object? supplied) {
  final strategy = FeatureRolloutStrategy(
    id: 'list',
    value: 'matched',
    attributes: [
      FeatureRolloutStrategyAttribute(
        conditional: conditional,
        type: type,
        fieldName: 'f',
        values: values,
      ),
    ],
  );
  return const ApplyFeature()
      .apply(
        [strategy],
        'key',
        'fv',
        MapStrategyContext({'f': ?supplied}),
      )
      .matched;
}

void main() {
  final cases = <(String, _T, _C, List<dynamic>, Object?, bool)>[
    (
      'an excluded element',
      _T.STRING,
      _C.EXCLUDES,
      ['kwong'],
      ['kwong pastry', 'omu&co'],
      false,
    ),
    (
      'no excluded element',
      _T.STRING,
      _C.EXCLUDES,
      ['kwong'],
      ['omu&co', 'chago'],
      true,
    ),
    (
      'NOT_EQUALS one of them',
      _T.STRING,
      _C.NOT_EQUALS,
      ['ling'],
      ['orm', 'ling'],
      false,
    ),
    ('EQUALS any one', _T.STRING, _C.EQUALS, ['ling'], ['orm', 'ling'], true),
    ('an empty list', _T.STRING, _C.EXCLUDES, ['kwong'], <String>[], false),
    ('a number among others', _T.NUMBER, _C.EQUALS, [5], ['tofu', 5], true),
    (
      'NOT_EQUALS a number among others',
      _T.NUMBER,
      _C.NOT_EQUALS,
      [5],
      ['tofu', 5],
      false,
    ),
    ('tofu is dropped', _T.NUMBER, _C.NOT_EQUALS, [5], ['tofu', 6], true),
    ('nothing left', _T.NUMBER, _C.NOT_EQUALS, [5], ['tofu'], false),
    ('unsupported, lists too', _T.NUMBER, _C.EXCLUDES, [5], [6, 7], false),
    (
      'a version in range',
      _T.SEMANTIC_VERSION,
      _C.EXCLUDES,
      ['^1.0.0'],
      ['2.0.0', '1.5.0'],
      false,
    ),
    (
      'juad is dropped',
      _T.SEMANTIC_VERSION,
      _C.EXCLUDES,
      ['^1.0.0'],
      ['2.0.0', 'juad'],
      true,
    ),
    (
      'a boolean equal',
      _T.BOOLEAN,
      _C.NOT_EQUALS,
      [true],
      ['false', true],
      false,
    ),
    (
      'fiona is dropped',
      _T.BOOLEAN,
      _C.NOT_EQUALS,
      [true],
      [false, 'fiona'],
      true,
    ),
    ('no values', _T.BOOLEAN, _C.NOT_EQUALS, <dynamic>[], [false], false),
    ('any case', _T.BOOLEAN, _C.EQUALS, [true], 'TRUE', true),
    ('not a boolean', _T.BOOLEAN, _C.EQUALS, [false], 'uni', false),
    (
      'not replaced by today',
      _T.DATE,
      _C.EQUALS,
      ['2020-06-15'],
      ['char-siu'],
      false,
    ),
    (
      'char-siu is dropped',
      _T.DATE,
      _C.NOT_EQUALS,
      ['2020-06-15'],
      ['char-siu', '2020-06-16'],
      true,
    ),
    (
      'an address in the block',
      _T.IP_ADDRESS,
      _C.NOT_EQUALS,
      ['10.0.0.0/8'],
      ['192.168.1.1', '10.1.2.3'],
      false,
    ),
    (
      'IPv6 is dropped',
      _T.IP_ADDRESS,
      _C.EXCLUDES,
      ['10.0.0.0/8'],
      ['::1', '192.168.1.1'],
      true,
    ),
    ('only IPv6', _T.IP_ADDRESS, _C.EXCLUDES, ['10.0.0.0/8'], ['::1'], false),
  ];

  for (final (name, type, conditional, values, supplied, result) in cases) {
    test('$name: $type $conditional $values against $supplied is $result', () {
      expect(_matches(type, conditional, values, supplied), result);
    });
  }
}
