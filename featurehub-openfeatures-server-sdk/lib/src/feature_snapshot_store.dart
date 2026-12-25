import 'dart:async';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:logging/logging.dart';

import 'features_sha.dart';

final _log = Logger('featurehub_snapshot_store');

/// The source [FeatureSnapshotStore] would give features it loads; it never
/// loads any.
const snapshotStoreSource = 'snapshot-store';

/// Thrown by [FeatureSnapshotStore.featureSnapshot] before the store has any
/// features (a server answers 503).
class FeatureSnapshotNotReady implements Exception {
  final String message;

  const FeatureSnapshotNotReady(this.message);

  @override
  String toString() => 'FeatureSnapshotNotReady: $message';
}

/// A snapshot for one request, and its ETag, which the server sends as it
/// is.
class ServedSnapshot {
  final FeatureSnapshot snapshot;

  /// The snapshot's sha in quotes, `"<sha>"`.
  final String etag;

  const ServedSnapshot(this.snapshot, this.etag);
}

/// Serves your own server's clients the features of its FeatureHub
/// connection, as snapshots (feature-snapshot-protocol.yaml
/// server.snapshot_store): a [FeatureStore] to give the server provider's
/// `stores`, which follows the provider's features and builds each request's
/// [FeatureSnapshot] and ETag ([featureSnapshot], [etagFor]).
///
/// It supplies no features. It keeps its own copy of them as delivered,
/// with their sha. It refuses to attach to a
/// server-evaluated API key: FeatureHub sends those features evaluated for
/// the server's own context, so every client would get that context's
/// values; it then has no features, and [featureSnapshot] throws
/// [FeatureSnapshotNotReady].
///
/// With a context, each feature is evaluated for it, without value
/// interceptors. That is from the store's copy, which has the latest
/// features: in catch and release mode, clients get updates that the
/// provider's own flags are still holding back. With none, the server's code
/// chooses ([featureSnapshot]'s `includeStrategies`): evaluate as for an
/// empty context (the default), or serve the features as delivered,
/// strategies included, for clients that evaluate locally (a provider with
/// `sendContext: false`, the default). A server that leaves the default
/// cannot serve clients that evaluate locally: they send no context, and
/// would get every feature's default value. Serving strategies exposes
/// every strategy and its values, so do it only for trusted clients.
///
/// The ETag changes only when the features or the context do. A DATE or
/// DATETIME attribute the context does not supply is compared against the
/// current time, so an evaluated value can change as time passes while a
/// client holding the ETag is told it has not (304) until the features next
/// change.
class FeatureSnapshotStore implements FeatureStore {
  ClientFeatureRepository? _repository;
  StreamSubscription<RawFeatureUpdate>? _subscription;

  /// The features by id, as delivered.
  final Map<String, FeatureState> _copy = {};
  bool _ready = false;

  /// FeatureHub has sent a full set: another store's features may be out of
  /// date.
  bool _sourceSetReceived = false;
  String _shaInput = '';

  @override
  bool get connected => _subscription != null;

  /// True once the store has features to serve: a full set, or features the
  /// repository already held when it attached.
  bool get ready => _ready;

  @override
  Future<void> attach(FeatureStoreTarget target) async {
    if (_subscription != null) {
      throw StateError(
        'FeatureSnapshotStore is attached to another repository',
      );
    }
    if (target.sendsContext ||
        (target.apiKey != null && !target.clientEvaluated)) {
      _log.severe(
        'FeatureSnapshotStore: refusing to attach to a source that is sent '
        'the context (a server-evaluated API key, or sendContext): its '
        'features are evaluated for this server\'s own context, so every '
        'client would get its values. Use a client-evaluated key (one '
        'containing *), or a source with sendContext false.',
      );
      return;
    }
    final repository = target.repository;
    _repository = repository;
    // a store attached before this one may already have loaded features
    _sourceSetReceived = repository.sourceSetReceived;
    final held = repository.featureStates.toList();
    if (held.isNotEmpty) _replace(held);
    _subscription = repository.rawFeatureUpdates.listen(_update);
  }

  void _update(RawFeatureUpdate update) {
    if (update.source == snapshotStoreSource) return;
    switch (update) {
      case FeaturesReceived(:final features):
        if (update.source == featureHubEdgeSource) _sourceSetReceived = true;
        _replace(_current(features, update.source));
      case FeatureReceived(feature: final received):
        final feature = _current([received], update.source).single;
        final held = _copy[feature.id];
        if (held != null &&
            (held.version > feature.version || sameFeature(held, feature))) {
          return;
        }
        _copy[feature.id] = feature.copyWith();
        _changed();
      case FeatureDeleted(:final key, :final id):
        final before = _copy.length;
        _copy.removeWhere(
          (fid, f) => id == null || fid.isEmpty ? f.key == key : fid == id,
        );
        if (_copy.length != before) _changed();
    }
  }

  /// What the repository makes of [features]: the updates followed carry what
  /// a store sent, whether or not the repository applied it.
  List<FeatureState> _current(List<FeatureState> features, String source) =>
      _sourceSetReceived && source != featureHubEdgeSource
      ? withoutOutdated(features, _copy)
      : features;

  void _replace(Iterable<FeatureState> features) {
    _copy
      ..clear()
      ..addEntries(features.map((f) => MapEntry(f.id, f.copyWith())));
    _ready = true;
    _changed();
  }

  void _changed() {
    _shaInput = featuresShaInput(_copy.values);
  }

  /// The snapshot for [context] (an OpenFeature evaluation context in map
  /// form; null and empty mean none) and its ETag.
  ///
  /// With a context it is evaluated for it, whatever [includeStrategies]
  /// says. With none, it is evaluated as for an empty context unless
  /// [includeStrategies] is true, when the features are given as delivered,
  /// strategies included. Value interceptors are not applied.
  ///
  /// Throws [FeatureSnapshotNotReady] before the store has features, and an
  /// [InvalidContextException] for a context FeatureHub cannot represent.
  ServedSnapshot featureSnapshot({
    Map<String, Object?>? context,
    bool includeStrategies = false,
  }) {
    final repository = _repository;
    if (!_ready || repository == null) {
      throw const FeatureSnapshotNotReady('no features yet');
    }
    final mapped = mapEvaluationContext(context ?? const {});
    final asDelivered =
        (context == null || context.isEmpty) && includeStrategies;
    // one consistent view of the copy
    final copy = _copy.values.toList();
    final input = _shaInput;

    final List<FeatureState> features;
    if (asDelivered) {
      features = [for (final f in copy) f.copyWith()];
    } else {
      final strategyContext = mapped.strategyContext;
      features = [
        for (final f in copy) _evaluated(repository, f, strategyContext),
      ];
    }
    final header = asDelivered ? null : mapped.header;
    final sha = snapshotSha(input, evaluated: !asDelivered, header: header);
    return ServedSnapshot(FeatureSnapshot(sha, features), '"$sha"');
  }

  /// The ETag [featureSnapshot] would give for the same arguments, without
  /// evaluating anything: for the If-None-Match check.
  ///
  /// Throws as [featureSnapshot] does.
  String etagFor({
    Map<String, Object?>? context,
    bool includeStrategies = false,
  }) {
    if (!_ready || _repository == null) {
      throw const FeatureSnapshotNotReady('no features yet');
    }
    final mapped = mapEvaluationContext(context ?? const {});
    final asDelivered =
        (context == null || context.isEmpty) && includeStrategies;
    final sha = snapshotSha(
      _shaInput,
      evaluated: !asDelivered,
      header: asDelivered ? null : mapped.header,
    );
    return '"$sha"';
  }

  static FeatureState _evaluated(
    ClientFeatureRepository repository,
    FeatureState fs,
    StrategyContext context,
  ) {
    final evaluated = repository.evaluateState(fs, context: context);
    return FeatureState(
      id: fs.id,
      key: fs.key,
      l: fs.l,
      version: fs.version,
      type: fs.type,
      value: evaluated.value,
      v: evaluated.strategyId,
      fp: fs.fp == null ? null : Map.of(fs.fp!),
      environmentId: fs.environmentId,
    );
  }

  @override
  Future<void> close() async {
    await _subscription?.cancel();
    _subscription = null;
    _repository = null;
    _copy.clear();
    _ready = false;
    _sourceSetReceived = false;
    _shaInput = '';
  }
}
