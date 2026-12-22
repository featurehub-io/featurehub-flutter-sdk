import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

void main() {
  for (final conditional in [
    RolloutStrategyAttributeConditional.EQUALS,
    RolloutStrategyAttributeConditional.INCLUDES,
  ]) {
    test('an invalid block among the values is ignored: '
        '${conditional.name}', () {
      for (final invalid in ['2001:db8::/32', '10.0.0.0/33', 'kwong']) {
        for (final values in [
          [invalid, '10.0.0.0/8'],
          ['10.0.0.0/8', invalid],
        ]) {
          for (final (address, matches) in [
            ('10.1.1.1', true),
            ('8.8.8.8', false),
            ('2001:db8::1', false),
          ]) {
            final applied = const ApplyFeature().apply(
              [
                FeatureRolloutStrategy(
                  id: 'ip',
                  value: 'matched',
                  attributes: [
                    FeatureRolloutStrategyAttribute(
                      conditional: conditional,
                      type: RolloutStrategyFieldType.IP_ADDRESS,
                      fieldName: 'ip',
                      values: values,
                    ),
                  ],
                ),
              ],
              'key',
              'fv',
              MapStrategyContext({'ip': address}),
            );
            expect(applied.matched, matches, reason: '$address in $values');
          }
        }
      }
    });
  }

  // matchers.IP_ADDRESS.invalid: no address can be said to be outside a block
  // that cannot be read (mixed_ip_vectors)
  test('with an invalid block, NOT_EQUALS and EXCLUDES never match', () {
    for (final conditional in [
      RolloutStrategyAttributeConditional.NOT_EQUALS,
      RolloutStrategyAttributeConditional.EXCLUDES,
    ]) {
      for (final invalid in ['2001:db8::/32', '10.0.0.0/33']) {
        for (final values in [
          [invalid, '10.0.0.0/8'],
          ['10.0.0.0/8', invalid],
        ]) {
          for (final address in ['8.8.8.8', '10.1.1.1']) {
            final attribute = FeatureRolloutStrategyAttribute(
              conditional: conditional,
              type: RolloutStrategyFieldType.IP_ADDRESS,
              fieldName: 'ip',
              values: values,
            );
            expect(
              const IPNetworkMatcher().match(address, attribute),
              false,
              reason: '$address ${conditional.name} $values',
            );
          }
        }
      }
    }
  });
}
