import 'package:featurehub_client_api/api.dart';

import '../transport/safe_text.dart';

/// The source of updates from FeatureHub Edge (streaming or polling).
const featureHubEdgeSource = 'featurehub-edge';

/// Whether [source] is a [FeatureStore]'s: its name ends in `-store`, as that
/// of your own store must. Any other stands for FeatureHub, whatever it is
/// called.
bool isFeatureStoreSource(String source) => source.endsWith('-store');

/// A feature change received by a repository, before any catch and release
/// handling: exactly what arrived, and where from.
///
/// A [ClientFeatureRepository] publishes these on
/// [ClientFeatureRepository.rawFeatureUpdates] so that a store (see
/// [FeatureStore]) can keep a copy of the features, for example to start
/// with them after a restart, or to share them between processes. The
/// [source] lets a store ignore the updates it supplied itself.
sealed class RawFeatureUpdate {
  /// Where the update came from: [featureHubEdgeSource] for FeatureHub,
  /// otherwise the source given to [ClientFeatureRepository.notify] (e.g. a
  /// store replaying the features it holds: see [isFeatureStoreSource]).
  final String source;

  /// The context the repository had when the update arrived, as its
  /// `x-featurehub` header (null for none). Updates are delivered
  /// asynchronously, so the repository's context may have changed since: for
  /// features evaluated for a context, this is the one they belong to.
  final String? contextHeader;

  const RawFeatureUpdate(this.source, {this.contextHeader});
}

/// A complete set of features, replacing all previous ones.
final class FeaturesReceived extends RawFeatureUpdate {
  final List<FeatureState> features;

  const FeaturesReceived(this.features, super.source, {super.contextHeader});

  @override
  String toString() => 'FeaturesReceived(${features.length} from $source)';
}

/// A single feature, added or changed. Prefer [FeatureState.id] to identify
/// it: a feature's key can change.
final class FeatureReceived extends RawFeatureUpdate {
  final FeatureState feature;

  const FeatureReceived(this.feature, super.source, {super.contextHeader});

  @override
  String toString() => 'FeatureReceived(${safeKey(feature.key)} from $source)';
}

/// A feature was deleted. A deletion only needs the feature's [key] (unique
/// in an environment); its [id] is given when the source sent one.
final class FeatureDeleted extends RawFeatureUpdate {
  final String key;
  final String? id;

  const FeatureDeleted(this.key, this.id, super.source, {super.contextHeader});

  @override
  String toString() => 'FeatureDeleted(${safeKey(key)} from $source)';
}
