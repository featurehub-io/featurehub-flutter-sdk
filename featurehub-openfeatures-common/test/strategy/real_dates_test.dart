// rollout-strategies.yaml matchers.iso_date_time.real, with its
// invalid_date_vectors
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

bool _matches(
  RolloutStrategyFieldType type,
  RolloutStrategyAttributeConditional conditional,
  String supplied,
) => const ApplyFeature()
    .apply(
      [
        FeatureRolloutStrategy(
          id: 'date',
          value: 'matched',
          attributes: [
            FeatureRolloutStrategyAttribute(
              conditional: conditional,
              type: type,
              fieldName: 'opened',
              values: ['1999-01-01'],
            ),
          ],
        ),
      ],
      'key',
      'fv',
      MapStrategyContext({'opened': supplied}),
    )
    .matched;

void main() {
  for (final type in [
    RolloutStrategyFieldType.DATE,
    RolloutStrategyFieldType.DATETIME,
  ]) {
    for (final text in [
      '2020-13-45',
      '2020-00-10',
      '2020-02-30',
      '2021-02-29',
      '2020-04-31',
      '2020-02-30T10:00:00Z',
      '2021-05-05T24:00:00Z',
      '2021-05-05T10:60:00Z',
      '2021-05-05T23:59:60Z',
      '2021-05-05T10:00:00+24:00',
      '2021-05-05T10:00:00+05:75',
      '2021-05-05T10:00:00+99:99',
    ]) {
      test('$text is not a ${type.name}', () {
        expect(parseIsoDateTime(text), isNull);
        for (final conditional in [
          RolloutStrategyAttributeConditional.GREATER,
          RolloutStrategyAttributeConditional.NOT_EQUALS,
        ]) {
          expect(_matches(type, conditional, text), false);
        }
      });
    }
    for (final text in [
      '2020-02-29',
      '2021-05-05T23:59:59Z',
      '2021-05-05T10:00:00+23:59',
    ]) {
      test('$text is a ${type.name}', () {
        expect(
          _matches(type, RolloutStrategyAttributeConditional.GREATER, text),
          true,
        );
      });
    }
  }

  test('a real date-time is its instant in UTC', () {
    for (final (text, utc) in [
      ('2020-02-29', DateTime.utc(2020, 2, 29)),
      ('2021-05-05T10:00', DateTime.utc(2021, 5, 5, 10)),
      (' 2021-05-05t10:00:01.5z ', DateTime.utc(2021, 5, 5, 10, 0, 1, 500)),
      ('2021-05-05T01:30:00+0700', DateTime.utc(2021, 5, 4, 18, 30)),
      ('2021-05-05T23:00:00-02:30', DateTime.utc(2021, 5, 6, 1, 30)),
    ]) {
      expect(parseIsoDateTime(text), utc, reason: text);
    }
  });
}
