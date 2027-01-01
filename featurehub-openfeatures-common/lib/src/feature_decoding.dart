import 'package:collection/collection.dart';
import 'package:featurehub_client_api/api.dart';
import 'package:logging/logging.dart';

import 'transport/safe_text.dart';

final _log = Logger('FeatureHub');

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

/// The features a store reads: [decodeFeatureState] for each in [json], leaving
/// out (and logging) those that are not valid.
///
/// Throws a [FormatException] if there are entries, but not one is valid: that
/// is an unreadable set, not an empty one.
List<FeatureState> decodeFeatureStates(Iterable<dynamic> json) {
  final features = <FeatureState>[];
  for (final feature in json) {
    try {
      features.add(
        decodeFeatureState(Map<String, dynamic>.from(feature as Map)),
      );
    } catch (_) {
      // (its error can quote what it found)
      _log.warning(
        'featurehub: ignoring an invalid stored feature: ${safeFeature(feature)}',
      );
    }
  }
  if (features.isEmpty && json.isNotEmpty) {
    throw const FormatException('No valid feature in the stored set');
  }
  return features;
}

/// True if [a] and [b] are the same, so one is no change from the other: the
/// same version, value, `v`, lock, id, key, type and strategies.
bool sameFeature(FeatureState a, FeatureState b) =>
    identical(a, b) ||
    a.version == b.version &&
        a.value == b.value &&
        a.v == b.v &&
        (a.l == true) == (b.l == true) &&
        a.id == b.id &&
        a.key == b.key &&
        a.type == b.type &&
        sameStrategies(a.strategies, b.strategies);

/// A store's [features], with those whose key or type is out of date as they
/// are in [known] (by id: what FeatureHub has sent). FeatureHub renames a
/// feature, or changes its type, without giving it a new version, so a store
/// may have it as it was: once FeatureHub has sent a full set, that must not
/// undo the change.
List<FeatureState> withoutOutdated(
  List<FeatureState> features,
  Map<String?, FeatureState> known,
) {
  // the keys of those renamed since. The store may still have a feature that
  // had one of them before, and was deleted, or renamed too: that one is kept
  // as it is in known
  final taken = <String, String>{};
  final current = <FeatureState>[];
  for (final f in features) {
    final k = known[f.id];
    // (under another key, an older copy is from before the rename as well)
    if (k != null &&
        (k.key != f.key
            ? f.version <= k.version
            : f.version == k.version && k.type != f.type)) {
      if (k.key != f.key) taken[k.key] = k.id;
      current.add(k);
    } else {
      current.add(f);
    }
  }
  bool isTaken(FeatureState f) => (taken[f.key] ?? f.id) != f.id;
  return [
    // (first, so that a feature the store has under the same key is compared
    // with it, as the last for a key is the one used)
    for (final f in current)
      if (isTaken(f)) ?known[f.id],
    for (final f in current)
      if (!isTaken(f)) f,
  ];
}

/// True if [a] and [b] have the same content in the same order. Null and
/// empty are both no strategies.
bool sameStrategies(
  List<FeatureRolloutStrategy>? a,
  List<FeatureRolloutStrategy>? b,
) => _sameList(
  a,
  b,
  (x, y) =>
      x.id == y.id &&
      x.percentage == y.percentage &&
      x.value == y.value &&
      _sameList(x.percentageAttributes, y.percentageAttributes, _equal) &&
      _sameList(x.attributes, y.attributes, _sameAttribute),
);

bool _sameAttribute(
  FeatureRolloutStrategyAttribute a,
  FeatureRolloutStrategyAttribute b,
) => a is UnknownStrategyAttribute || b is UnknownStrategyAttribute
    ? a is UnknownStrategyAttribute &&
          b is UnknownStrategyAttribute &&
          const DeepCollectionEquality().equals(a._json, b._json)
    : a.id == b.id &&
          a.fieldName == b.fieldName &&
          a.conditional == b.conditional &&
          a.type == b.type &&
          _sameList(a.values, b.values, _equal);

bool _equal(Object? a, Object? b) => a == b;

bool _sameList<T>(List<T>? a, List<T>? b, bool Function(T, T) same) {
  if (identical(a, b)) return true;
  final length = a?.length ?? 0;
  if (length != (b?.length ?? 0)) return false;
  for (var i = 0; i < length; i++) {
    if (!same(a![i], b![i])) return false;
  }
  return true;
}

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
