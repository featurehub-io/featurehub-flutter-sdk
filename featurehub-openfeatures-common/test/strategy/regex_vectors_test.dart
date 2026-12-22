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
}
