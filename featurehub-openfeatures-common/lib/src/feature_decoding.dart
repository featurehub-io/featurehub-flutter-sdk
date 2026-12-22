import 'package:featurehub_client_api/api.dart';

/// A feature from its JSON, as [FeatureState.fromJson], except that a rollout
/// strategy attribute this SDK cannot read (a type or conditional FeatureHub
/// has added since, or none) does not make the whole feature unreadable: that
/// attribute never matches, so its strategy does not apply, and the feature's
/// other strategies and default value still do. [FeatureState.toJson] gives
/// such an attribute back as it came.
///
/// Throws for a feature that is not valid: without an id, key, version or a
/// known type.
FeatureState decodeFeatureState(Map<String, dynamic> json) {
  final strategies = json['strategies'];
  if (strategies is! List) return FeatureState.fromJson(json);

  final decoded = [
    for (final strategy in strategies)
      _strategy(Map<String, dynamic>.from(strategy as Map)),
  ];
  return FeatureState.fromJson({...json, 'strategies': null})
    ..strategies = decoded;
}

/// [decodeFeatureState] for each feature in [json].
List<FeatureState> decodeFeatureStates(List<dynamic> json) => [
  for (final feature in json)
    decodeFeatureState(Map<String, dynamic>.from(feature as Map)),
];

FeatureRolloutStrategy _strategy(Map<String, dynamic> json) {
  final attributes = json['attributes'];
  if (attributes is! List) return FeatureRolloutStrategy.fromJson(json);
  return FeatureRolloutStrategy.fromJson({...json, 'attributes': null})
    ..attributes = [
      for (final attribute in attributes)
        _attribute(Map<String, dynamic>.from(attribute as Map)),
    ];
}

FeatureRolloutStrategyAttribute _attribute(Map<String, dynamic> json) {
  final known =
      RolloutStrategyFieldTypeExtension.fromJson(json['type']) != null &&
      RolloutStrategyAttributeConditionalExtension.fromJson(
            json['conditional'],
          ) !=
          null;
  return known
      ? FeatureRolloutStrategyAttribute.fromJson(json)
      : UnknownStrategyAttribute(json);
}

/// A rollout strategy attribute whose type or conditional this SDK does not
/// know: it never matches (`ApplyFeature` checks for it).
class UnknownStrategyAttribute extends FeatureRolloutStrategyAttribute {
  final Map<String, dynamic> _json;

  /// (the type and conditional are only placeholders: the model needs some)
  UnknownStrategyAttribute(this._json)
    : super(
        id: '${_json['id'] ?? ''}',
        fieldName: '${_json['fieldName'] ?? ''}',
        conditional: RolloutStrategyAttributeConditional.EQUALS,
        type: RolloutStrategyFieldType.STRING,
        values: switch (_json['values']) {
          final List<dynamic> values => values,
          _ => null,
        },
      );

  @override
  Map<String, dynamic> toJson() => Map.of(_json);

  @override
  FeatureRolloutStrategyAttribute copyWith({
    String? id,
    RolloutStrategyAttributeConditional? conditional,
    String? fieldName,
    List<dynamic>? values,
    RolloutStrategyFieldType? type,
  }) => UnknownStrategyAttribute({
    ..._json,
    'id': ?id,
    'conditional': ?conditional?.toJson(),
    'fieldName': ?fieldName,
    'values': ?values,
    'type': ?type?.toJson(),
  });
}
