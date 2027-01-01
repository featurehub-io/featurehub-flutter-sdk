import 'dart:async';

import 'package:featurehub_client_api/api.dart';

import '../feature_decoding.dart';
import '../repository.dart';

/// Why a provider went stale (see [ProviderStateTracker]).
enum StaleCause {
  /// The environment is stale: FeatureHub answered `236` (polling) or sent
  /// `edge.stale` (streaming), and will send no further updates.
  environmentStale,

  /// The source failed for good after features had arrived: a 4xx rejection,
  /// or a browser connection error.
  connectionFailed,
}

/// Turns a repository's changes into the OpenFeature provider events the
/// FeatureHub providers emit once they are ready: configuration changed
/// (with the changed flag keys) when features change, and stale when the
/// features will never be updated again.
///
/// A provider goes stale only on a permanent stop after features have
/// arrived: the environment going stale ([StaleCause.environmentStale],
/// [ClientFeatureRepository.environmentStale]), or the source failing for
/// good ([StaleCause.connectionFailed],
/// [ClientFeatureRepository.connectionFailed]). Not on readiness
/// [Readyness.Stale] by itself, which is also a context change in progress. It is
/// reported once, and the provider keeps resolving from the last features. Only
/// another connection in place of the one that stopped
/// ([ClientFeatureRepository.connectionReplaced]) ends it: the provider is ready
/// again once that one's features arrive. A lost connection that is being
/// re-established (a `bye`) is not reported: the provider stays ready, and the
/// features arrive again when it reconnects. (A failure before any features is an initialization
/// error, handled by the provider, not here.)
class ProviderStateTracker {
  final ClientFeatureRepository repository;

  /// The provider went stale: called once for each connection that stops for
  /// good.
  final void Function(StaleCause cause) onStale;

  /// The provider was stale, and is ready again: another connection has
  /// replaced the one that had stopped, and its features have arrived.
  final void Function()? onReady;
  final void Function(List<String> flagsChanged) onFlagsChanged;

  final _subscriptions = <StreamSubscription<Object?>>[];
  Map<String, FeatureState> _seen;
  int _contexts;
  bool _stale = false;
  bool _contextLate = false;

  /// Starts tracking; call once the repository is ready. Events are
  /// delivered asynchronously, so a provider's READY comes first even if the
  /// source had already stopped.
  ProviderStateTracker(
    this.repository, {
    required this.onStale,
    required this.onFlagsChanged,
    this.onReady,
  }) : _seen = _current(repository),
       _contexts = repository.contextsReceived {
    _subscriptions
      ..add(
        // not readiness: a Stale readiness alone is a context change in
        // progress, which is not a reason to report stale
        repository.connectionFailedStream.listen(
          (failed) => failed
              ? _goStale(StaleCause.connectionFailed)
              : _checkRecovered(),
        ),
      )
      ..add(
        repository.environmentStaleStream.listen(
          (stale) =>
              stale ? _goStale(StaleCause.environmentStale) : _checkRecovered(),
        ),
      )
      ..add(
        // applied changes only: in catch and release mode, caught updates are
        // announced when they are released
        repository.featuresChangedStream.listen((_) => _changed()),
      )
      ..add(
        // a late context's features may differ in nothing at all
        repository.readynessStream.listen((_) {
          if (_contextLate) _changed();
          _checkRecovered();
        }),
      );
  }

  /// True after a context change timed out (set by a provider whose
  /// application waits for the change): when its features do arrive, every
  /// flag is reported as changed, though no version may have, as the
  /// application has shown defaults since. Set it to false when another
  /// change starts.
  set contextLate(bool late) => _contextLate = late;

  /// True once the provider has gone stale: its source has stopped for good,
  /// and no other connection has replaced it.
  bool get stale => _stale && _stopped;

  bool get _stopped =>
      repository.connectionFailed || repository.environmentStale;

  /// The provider was stale, and waits for the new connection's features.
  bool _recovering = false;

  void _goStale(StaleCause cause) {
    if (_stale) return;
    _stale = true;
    // (stale still, if it had not become ready since)
    if (_recovering) {
      _recovering = false;
      return;
    }
    onStale(cause);
  }

  void _checkRecovered() {
    if (_stopped) return;
    if (_stale) {
      _stale = false;
      _recovering = true;
    }
    if (!_recovering || repository.readyness != Readyness.Ready) return;
    _recovering = false;
    onReady?.call();
  }

  static Map<String, FeatureState> _current(ClientFeatureRepository repo) => {
    for (final fs in repo.featureStates) fs.key: fs,
  };

  void _changed() {
    final current = _current(repository);
    // another context's features have other values, though none has changed
    final newContext = _contexts != repository.contextsReceived;
    _contexts = repository.contextsReceived;
    bool same(FeatureState? a, FeatureState b) =>
        a != null &&
        (newContext
            ? a.version == b.version && a.id == b.id
            : sameFeature(a, b));
    final late = _contextLate && repository.readyness == Readyness.Ready;
    if (late) _contextLate = false;
    final changed = <String>{
      if (late) ...current.keys,
      for (final e in current.entries)
        if (!same(_seen[e.key], e.value)) e.key,
      for (final key in _seen.keys)
        if (!current.containsKey(key)) key,
    };
    _seen = current;
    if (changed.isNotEmpty) onFlagsChanged(changed.toList());
  }

  /// Stops tracking. Nothing is reported once this has been called, even if
  /// it is not awaited.
  Future<void> cancel() async {
    final cancelled = [for (final s in _subscriptions) s.cancel()];
    _subscriptions.clear();
    await Future.wait(cancelled);
  }
}
