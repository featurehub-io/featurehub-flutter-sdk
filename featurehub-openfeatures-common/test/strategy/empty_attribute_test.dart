// rollout-strategies.yaml algorithm.attributes_match: only an attribute the
// context does not have is compared as today / now; one given an empty list
// never matches. Through the public context APIs.
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

void main() {
  for (final type in [
    RolloutStrategyFieldType.DATE,
    RolloutStrategyFieldType.DATETIME,
  ]) {
    for (final conditional in [
      RolloutStrategyAttributeConditional.GREATER,
      RolloutStrategyAttributeConditional.NOT_EQUALS,
      RolloutStrategyAttributeConditional.EXCLUDES,
    ]) {
      test('${type.name} ${conditional.name}', () {
        final strategy = FeatureRolloutStrategy(
          id: 'opened',
          value: 'matched',
          attributes: [
            FeatureRolloutStrategyAttribute(
              conditional: conditional,
              type: type,
              fieldName: 'opened',
              values: ['1999-01-01T00:00:00Z'],
            ),
          ],
        );
        bool matches(StrategyContext context) => const ApplyFeature()
            .apply([strategy], 'pastry', 'fv', context)
            .matched;
        MappedContext mapped(Map<String, Object?> extra) =>
            mapEvaluationContext({'targetingKey': 'ling', ...extra});

        final context = ClientFeatureRepository().clientContext.userKey('ling');
        final absent = matches(context);
        expect(matches(context.attrs('opened', [])), false);
        expect(matches(mapped({'opened': <String>[]}).strategyContext), false);
        // (EXCLUDES may not be supported for the type: it then never matches)
        expect(matches(mapped({}).strategyContext), absent);
        if (conditional != RolloutStrategyAttributeConditional.EXCLUDES) {
          expect(absent, true);
        }
      });
    }
  }
}
