import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

void main() {
  test('an invalid pattern among the values does not stop the others', () {
    // rollout-strategies.yaml matchers.mixed_regex_vectors
    for (final (invalid, supplied, matches) in [
      ('a++', 'orm', true),
      ('(', 'orm', true),
      ('[z-a]', 'ling', false),
    ]) {
      for (final values in [
        [invalid, r'^orm$'],
        [r'^orm$', invalid],
      ]) {
        final applied = const ApplyFeature().apply(
          [
            FeatureRolloutStrategy(
              id: 'regex',
              value: 'matched',
              attributes: [
                FeatureRolloutStrategyAttribute(
                  conditional: RolloutStrategyAttributeConditional.REGEX,
                  type: RolloutStrategyFieldType.STRING,
                  fieldName: 'name',
                  values: values,
                ),
              ],
            ),
          ],
          'key',
          'fv',
          MapStrategyContext({'name': supplied}),
        );
        expect(applied.matched, matches, reason: '$values');
      }
    }
  });
}
