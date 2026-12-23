// rollout-strategies.yaml matchers.regex_vectors: patterns that other engines
// reject or read differently from JavaScript
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

void main() {
  for (final (pattern, supplied, matches) in [
    (r'^[\w-\.]+$', 'kwong-pastry.co', true),
    (r'^[\w-.]+$', 'kwong-pastry.co', true),
    (r'^[\w-.]+$', 'omu&co', false),
    (r'^a\_b$', 'a_b', true),
    (r'^a[^]b$', 'a\nb', true),
    (r'^\s$', '\u00a0', true),
    (r'^\s$', '\ufeff', true),
    (r'^\s$', '\u0085', false),
    (r'^a++$', 'aa', false),
    (r'^a{2}+$', 'aa', false),
    (r'(?i)ling', 'LING', false),
    (r'[]', 'a', false),
    ('^[^\\S\\n]\$', ' ', true),
    ('^[^\\S\\n]\$', '\n', false),
    (r'^\Z$', 'Z', true),
    (r'^\a$', 'a', true),
    (r'^\h$', 'h', true),
    (r'^[\d-a-c]$', '-', true),
    (r'^[\d-a-c]$', 'b', false),
    (r'^.$', '\r', false),
    (r'^.$', '\u2028', false),
    (r'^\w$', '\u00e9', false),
    (r'é\b', '\u00e9', false),
    (r'^[a&&b]$', '&', true),
    (r'^a{,2}$', 'a{,2}', true),
    (r'a(?<=a)?', 'a', false),
    (r'a(?=b)?', 'a', true),
    // without flags \p, \P and \k are plain letters
    (r'^\p{L}$', 'p{L}', true),
    (r'^\p{L}$', 'o', false),
    (r'^\pL$', 'pL', true),
    (r'^\p{2}$', 'pp', true),
    (r'^[\p{L}]$', 'L', true),
    (r'^[\p{L}]$', 'o', false),
    (r'^\P{L}$', 'P{L}', true),
    (r'^\P{L}$', '1', false),
    (r'^\k$', 'k', true),
    (r'^\k<a>$', 'k<a>', true),
    // unless there is a named group, and \x and \u without their hex digits
    (r'^(?<a>x)\k<a>$', 'xx', true),
    (r'^\x$', 'x', true),
    (r'^\x4$', 'x4', true),
    (r'^\x41$', 'A', true),
    (r'^\u$', 'u', true),
    (r'^\u12$', 'u12', true),
    (r'^\u{2}$', 'uu', true),
    (r'^\u0041$', 'A', true),
    (r'^[\u{2}]$', '2', true),
    (r'^\\u{2}$', r'\uu', true),
    (r'^.$', '🍍', false),
    (r'^..$', '🍍', true),
    ('^[🍍]\$', '🍍', false),
  ]) {
    test('$pattern ${matches ? 'matches' : 'does not match'} '
        '${Uri.encodeComponent(supplied)}', () {
      final applied = const ApplyFeature().apply(
        [
          FeatureRolloutStrategy(
            id: 'regex',
            value: 'matched',
            attributes: [
              FeatureRolloutStrategyAttribute(
                conditional: RolloutStrategyAttributeConditional.REGEX,
                type: RolloutStrategyFieldType.STRING,
                fieldName: 'shop',
                values: [pattern],
              ),
            ],
          ),
        ],
        'key',
        'fv',
        MapStrategyContext({'shop': supplied}),
      );
      expect(applied.matched, matches);
    });
  }

  // unicode_vectors: code units are compared, never Unicode equivalence
  for (final (conditional, value, supplied, matches) in [
    (RolloutStrategyAttributeConditional.EQUALS, '\u00e9', 'e\u0301', false),
    (RolloutStrategyAttributeConditional.NOT_EQUALS, '\u00e9', 'e\u0301', true),
    (
      RolloutStrategyAttributeConditional.ENDS_WITH,
      '\u00e9',
      'cafe\u0301',
      false,
    ),
    (RolloutStrategyAttributeConditional.STARTS_WITH, 'e', 'e\u0301', true),
    (RolloutStrategyAttributeConditional.INCLUDES, '\u0301', 'e\u0301', true),
  ]) {
    test('$conditional ${Uri.encodeComponent(value)}: '
        '${Uri.encodeComponent(supplied)} is $matches', () {
      final applied = const ApplyFeature().apply(
        [
          FeatureRolloutStrategy(
            id: 'unicode',
            value: 'matched',
            attributes: [
              FeatureRolloutStrategyAttribute(
                conditional: conditional,
                type: RolloutStrategyFieldType.STRING,
                fieldName: 'shop',
                values: [value],
              ),
            ],
          ),
        ],
        'key',
        'fv',
        MapStrategyContext({'shop': supplied}),
      );
      expect(applied.matched, matches);
    });
  }
}
