import 'dart:async';
import 'dart:convert';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub.dart';
import 'package:logging/logging.dart';
import 'package:rxdart/rxdart.dart';
import 'transport/safe_text.dart';

/// A repository's readiness.
///
/// - [NotReady]: no features are held.
/// - [Ready]: features are held and are current (for the current context,
///   from a live source).
/// - [Stale]: features are held and keep being resolved, but may not be
///   current: a context change is in progress, or the source has stopped for
///   good ([ClientFeatureRepository.connectionFailed],
///   [ClientFeatureRepository.environmentStale]).
/// - [Failed]: final; the connection failed before any features were
///   received.
///
/// Ready never goes straight to NotReady (clearing goes Ready, Stale,
/// NotReady), NotReady never goes to Stale, and once a full set of features
/// has been received nothing makes readiness Failed.
// public API; kept as-is rather than renamed to lowerCamelCase
// ignore: constant_identifier_names
enum Readyness { NotReady, Ready, Stale, Failed }

abstract class FeatureStateHolder {
  bool get exists;
  bool? get booleanValue;
  String? get stringValue;
  num? get numberValue;
  String? get key;
  dynamic get jsonValue;
  FeatureValueType? get type;

  dynamic get value;

  int? get version;

  Stream<FeatureStateHolder> get featureUpdateStream;

  bool get isSet;
  bool get isEnabled;
  FeatureStateHolder copy();
}

/// An interceptor's answer for a feature: whether it supplies the value, and
/// the value it supplies.
class ValueMatch {
  final bool matched;

  /// The value: a bool, num or String (JSON features as a JSON string), or
  /// null for no value. Strings are converted to the type the flag is
  /// resolved as, so `'true'` resolves as a boolean and `'7'` as a number.
  final Object? value;

  const ValueMatch(this.matched, this.value);

  /// The interceptor does not supply this feature's value.
  static const ValueMatch none = ValueMatch(false, null);
}

/// Supplies feature values in place of those from FeatureHub, for example
/// local overrides during development. Register one with
/// [ClientFeatureRepository.addValueInterceptor], or give it to a provider's
/// `interceptors`.
///
/// The first registered interceptor that matches a feature supplies its
/// value.
abstract class ValueInterceptor {
  /// Whether this interceptor supplies the value of the feature [key].
  /// [featureState] is the feature as FeatureHub delivered it (null if it
  /// has not delivered it), so the value can match the feature's type.
  ValueMatch matched(String key, FeatureState? featureState);

  /// Releases any resources the interceptor holds.
  void close() {}
}

class _InterceptorHolder {
  final bool allowLockOverride;
  final ValueMatch Function(String key, FeatureState? featureState) match;
  final ValueInterceptor? interceptor;

  _InterceptorHolder(this.allowLockOverride, this.match, [this.interceptor]);
}

typedef FeatureValueInterceptor = ValueMatch Function(String? key);

class _FeatureStateBaseHolder implements FeatureStateHolder {
  dynamic _value;
  FeatureState? _featureState;
  BehaviorSubject<FeatureStateHolder>? _listeners;
  final ClientFeatureRepository _repo;

  List<_InterceptorHolder> get featureValueInterceptors =>
      _repo._featureValueInterceptors;

  @override
  String? get key => _featureState?.key;
  @override
  Stream<FeatureStateHolder> get featureUpdateStream => _listeners!.stream;

  _FeatureStateBaseHolder(_FeatureStateBaseHolder? fs, this._repo) {
    _listeners = fs?._listeners ?? BehaviorSubject<FeatureStateHolder>();
  }

  @override
  dynamic get value => _current;

  @override
  bool get isSet => _current != null;

  @override
  bool get isEnabled =>
      _featureState?.type == FeatureValueType.BOOLEAN && _current == true;

  /// The feature's value for the repository's [ClientContext]: the value of
  /// the first matching rollout strategy if the feature has any (only sent
  /// for client-evaluated API keys), otherwise its default value.
  dynamic get _current {
    final fs = _featureState;
    if (fs == null) return _value;
    final strategies = fs.strategies;
    if (strategies == null || strategies.isEmpty) return _value;
    final applied = _repo.applyFeature.apply(
      strategies,
      fs.key,
      fs.id,
      _repo.clientContext,
    );
    return applied.matched ? applied.value : _value;
  }

  bool get _locked => _featureState?.l == true;

  /// The feature no longer exists: this holder (which the application may
  /// hold) stays the key's, without a feature, until it comes back.
  void _removed() {
    _featureState = null;
    _value = null;
    _listeners!.add(this);
  }

  set featureState(FeatureState fs) {
    final oldValue = _value;
    final oldCurrent = _current;
    final wasLocked = _locked;
    _featureState = fs;
    _value = fs.value;
    // the strategies can change the value for this context while the default
    // stays the same
    if (oldValue != _value || oldCurrent != _current || wasLocked != _locked) {
      _listeners!.add(this);
    }
  }

  @override
  int? get version => _featureState?.version;

  @override
  bool get exists => _findIntercept(() => _current) != null;

  // interceptors may supply strings (e.g. from a dotenv file), which are
  // converted to the type asked for

  @override
  bool? get booleanValue => switch (_findIntercept(
    () => _featureState?.type == FeatureValueType.BOOLEAN ? _current : null,
  )) {
    final bool b => b,
    final String s => s.toLowerCase() == 'true',
    _ => null,
  };

  @override
  String? get stringValue => switch (_findIntercept(
    () =>
        (_featureState?.type == FeatureValueType.STRING ||
            _featureState?.type == FeatureValueType.JSON)
        ? _current
        : null,
  )) {
    null => null,
    final Object v => '$v',
  };

  @override
  num? get numberValue => switch (_findIntercept(
    () => _featureState?.type == FeatureValueType.NUMBER ? _current : null,
  )) {
    final num n => n,
    final String s => num.tryParse(s.trim()),
    _ => null,
  };

  @override
  dynamic get jsonValue {
    final body = _findIntercept(
      () => _featureState?.type == FeatureValueType.JSON ? _current : null,
    );

    return body is String ? jsonDecode(body) : body;
  }

  @override
  FeatureValueType? get type => _featureState?.type;

  @override
  FeatureStateHolder copy() {
    final copy = _FeatureStateBaseHolder(null, _repo);
    final fs = _featureState;
    if (fs != null) copy.featureState = fs;
    return copy;
  }

  dynamic _findIntercept(Function determineDefault) {
    final locked = _locked;

    final k = key;
    if (k != null) {
      for (final vi in featureValueInterceptors) {
        if (locked && !vi.allowLockOverride) continue;
        final vm = vi.match(k, _featureState);
        if (vm.matched) return vm.value;
      }
    }
    return determineDefault();
  }

  void shutdown() {
    _listeners!.close();
  }
}

final _log = Logger('FeatureHub');

/// What listeners are told, and how many connections had replaced another by
/// then.
class _Said<T> {
  final T value;
  final int replacements;

  const _Said(this.value, this.replacements);
}

class ClientFeatureRepository {
  bool _hasReceivedInitialState = false;
  // indexed by key
  final Map<String?, _FeatureStateBaseHolder> _features = {};
  Readyness _readynessState = Readyness.NotReady;
  final _readynessListeners = BehaviorSubject.seeded(
    const _Said(Readyness.NotReady, 0),
  );
  final _newFeatureStateAvailableListeners =
      PublishSubject<ClientFeatureRepository>();
  final _featuresChangedListeners = PublishSubject<ClientFeatureRepository>();
  final _rawUpdates = StreamController<RawFeatureUpdate>.broadcast();
  bool _catchAndReleaseMode = false;

  /// True once the first set of features from FeatureHub, or a failure, has
  /// arrived. Catch and release mode only takes effect after that, so it can
  /// be switched on before connecting without holding back the initial
  /// features or hiding the initial readiness. Features loaded from a store
  /// do not count: FeatureHub's first features replace them as normal.
  bool _initialStateResolved = false;

  /// The keys of a full set of features held back in catch and release mode
  /// (with any single features held back after it): on [release], features
  /// not among them are removed.
  Set<String>? _caughtFullSetKeys;

  /// The ids of the features held back that came in a full set from the
  /// source: on [release] each replaces another feature with its key.
  final Set<String> _caughtFromSource = {};

  /// Whether readiness is Ready only for features that are held back: a
  /// connection that replaces theirs drops them ([connectionReplaced]).
  bool _readyForCaught = false;

  bool _sourceSetReceived = false;

  /// Whether FeatureHub (or a transport, and not a store) has sent a full set
  /// for the current context: a store's features may then be out of date (see
  /// [withoutOutdated]).
  bool get sourceSetReceived => _sourceSetReceived;

  int _sourceSetsReceived = 0;

  /// How many full sets FeatureHub (or a transport, and not a store) has sent.
  int get sourceSetsReceived => _sourceSetsReceived;

  bool _sourceAnswered = false;

  /// Whether FeatureHub (or a transport, and not a store) has sent a full set,
  /// whatever the context. In read-only mode the shared store is the source.
  bool get sourceAnswered => _sourceAnswered;

  ({String? header})? _sourceContext;

  /// The context (its `x-featurehub` header, null for none) that the last full
  /// set from FeatureHub (or a transport, and not a store) was for; null if
  /// there has been none. A connection that replaces another finds out from it
  /// whose features are held.
  ({String? header})? get sourceContext => _sourceContext;

  /// A context change is in progress: the next full set is its features. Until
  /// it arrives a single feature or a delete changes nothing, as those held are
  /// the previous context's.
  bool _contextChanging = false;

  /// Whether a context change is in progress ([contextChanging]): the features
  /// held are the previous context's. Readiness [Readyness.Stale] alone does
  /// not say so: they may be the current one's, held since the source stopped.
  bool get contextChangeInProgress => _contextChanging;

  int _contextsReceived = 0;

  /// How many context changes' features have arrived: when it goes up, the
  /// features' values are those for another context, not changed features.
  int get contextsReceived => _contextsReceived;

  int _fullSetsReceived = 0;

  /// How many full sets of features have arrived, up to the source stopping
  /// for good. (Counted as each arrives, so before any event about it.)
  int get fullSetsReceived => _fullSetsReceived;

  bool get _catchActive => _catchAndReleaseMode && _initialStateResolved;

  // indexed by id (not key)
  final Map<String?, FeatureState> _catchReleaseStates = {};
  final List<_InterceptorHolder> _featureValueInterceptors = [];
  final ClientContext clientContext = ClientContext();

  /// Evaluates rollout strategies for client-evaluated API keys.
  final ApplyFeature applyFeature;

  ClientFeatureRepository({this.applyFeature = const ApplyFeature()});

  /// Emits the readiness now, then each change. A listener that another one
  /// told before it has replaced the connection is not told of the old one.
  Stream<Readyness> get readynessStream => _stillTrue(_readynessListeners);

  /// How many connections have replaced another ([connectionReplaced]).
  int _replacements = 0;

  /// Listeners are told one after another, and one may replace the connection:
  /// those after it are not told what was said of the old one, unless nothing
  /// has been said since, so it is still so.
  Stream<T> _stillTrue<T>(BehaviorSubject<_Said<T>> said) => said.stream
      .where((s) => s.replacements == _replacements || identical(s, said.value))
      .map((s) => s.value)
      .distinct();

  final _environmentStaleListeners = BehaviorSubject.seeded(
    const _Said(false, 0),
  );

  /// True once the source has said the environment is stale: FeatureHub
  /// answered `236`, or sent `config` with `edge.stale`. The features held
  /// are the last there will be: they stay usable (readiness is
  /// [Readyness.Stale]), but are no longer kept up to date. Providers report
  /// this as stale. A connection that replaces that one makes it false again
  /// ([connectionReplaced]).
  bool get environmentStale => _environmentStaleListeners.value.value;

  final _connectionFailedListeners = BehaviorSubject.seeded(
    const _Said(false, 0),
  );

  /// True once the connection updating the repository has failed for good
  /// (`notify(SSEResultState.failure, ...)`: a rejected API key, a browser
  /// connection error, no reconnection attempts left): it will send nothing
  /// more. Before any features readiness is then [Readyness.Failed];
  /// after them it is [Readyness.Stale] and the features keep being
  /// resolved. Providers report this as stale. A connection that replaces that
  /// one makes it false again ([connectionReplaced]).
  bool get connectionFailed => _connectionFailedListeners.value.value;

  /// Emits false, then true if and when the connection fails for good (see
  /// [connectionFailed]). Separate from [readynessStream].
  Stream<bool> get connectionFailedStream =>
      _stillTrue(_connectionFailedListeners);

  /// True once the source has stopped for good ([connectionFailed] or
  /// [environmentStale]): nothing will bring the features up to date.
  bool get _stoppedForGood => connectionFailed || environmentStale;

  /// Emits false, then true if and when the environment becomes stale (see
  /// [environmentStale]).
  Stream<bool> get environmentStaleStream =>
      _stillTrue(_environmentStaleListeners);

  /// Called by a transport when the source says the environment is stale and
  /// will send no further updates (after giving the last features). The
  /// transport then stops.
  void markEnvironmentStale() {
    if (_making case final making?) {
      making.add(markEnvironmentStale);
      return;
    }
    if (_environmentStaleListeners.isClosed || environmentStale) return;
    _log.warning(
      'featurehub: this environment has gone stale and will not receive '
      'further updates.',
    );
    // the features held are the last there will be; before any features
    // readiness is unchanged. Readiness is broadcast first, so a listener
    // told of the event finds it already Stale (repository.connection_events)
    if (_readynessState == Readyness.Ready) _setReadyness(Readyness.Stale);
    _environmentStaleListeners.add(_Said(true, _replacements));
  }

  /// A context change is in progress (the providers call this before asking
  /// the transport for the new context's features): readiness goes from
  /// [Readyness.Ready] to [Readyness.Stale], as the features held are for the
  /// old context. They are still resolved. The next full set of features
  /// makes it Ready again. Until then single features and deletes change
  /// nothing. Does nothing unless Ready.
  ///
  /// In catch and release mode that full set is applied at once, and discards
  /// the updates held back before it, which were for the old context. If it is
  /// a store's, the source's first full set after it is applied at once too.
  void contextChanging() {
    if (_hasReceivedInitialState && !_stoppedForGood) _contextChanging = true;
    // the features held are the last context's: a store's must replace them
    _sourceSetReceived = false;
    if (_readynessState == Readyness.Ready) _setReadyness(Readyness.Stale);
  }

  /// Readiness is broadcast only when it changes (the initial Ready, Stale ->
  /// Ready after a context change, ...): a full set that leaves it Ready, as
  /// every poll does, broadcasts nothing. Changed features have their own
  /// events ([featuresChangedStream], each feature's updates).
  void _setReadyness(Readyness readyness) {
    if (_readynessState == readyness) return;
    _readynessState = readyness;
    _broadcastReadynessState();
  }

  /// Readiness after a full set of features: Ready, unless nothing will bring
  /// them up to date (then Stale); Failed is final.
  void _fullSetReceived() {
    if (_readynessState == Readyness.Failed) return;
    _setReadyness(_stoppedForGood ? Readyness.Stale : Readyness.Ready);
  }

  /// Emits when new feature states are available: when they have been
  /// applied, or in catch and release mode, when they have been caught and are
  /// waiting for [release].
  Stream<ClientFeatureRepository> get newFeatureStateAvailableStream =>
      _newFeatureStateAvailableListeners.stream;

  /// Emits whenever changes to the features have been applied: updates
  /// (including those applied by [release]) and deletions. Unlike
  /// [newFeatureStateAvailableStream], it never emits for updates that are
  /// only caught in catch and release mode.
  Stream<ClientFeatureRepository> get featuresChangedStream =>
      _featuresChangedListeners.stream;

  void _featuresChanged() => _featuresChangedListeners.add(this);

  /// Every feature change as it arrives, before catch and release handling,
  /// with its source: for stores that keep a copy of the features (see
  /// [FeatureStore]). Events are delivered asynchronously.
  Stream<RawFeatureUpdate> get rawFeatureUpdates => _rawUpdates.stream;

  void _raw(RawFeatureUpdate update) {
    if (!_rawUpdates.isClosed) _rawUpdates.add(update);
  }

  /// [data] as a feature, or null (logged) if it is not a valid one: a
  /// feature needs an id, a key, a version and a type.
  static FeatureState? _featureState(dynamic data) {
    if (data is FeatureState) return data;
    if (data is Map) {
      try {
        return decodeFeatureState(Map<String, dynamic>.from(data));
      } catch (_) {
        // (its error can quote what it found)
        _log.warning(
          'featurehub: ignoring an invalid feature: ${safeFeature(data)}',
        );
        return null;
      }
    }
    _log.warning(
      'featurehub: ignoring an invalid feature: ${safeFeature(data)}',
    );
    return null;
  }

  /// [data] as a full set of features, or null (logged) if it is not a list.
  /// Entries that are not valid features are left out.
  static List<FeatureState>? _fullSet(dynamic data) {
    if (data is List<FeatureState>) return data;
    if (data is! List) {
      _log.warning(
        'featurehub: ignoring features that are not a list: '
        '${data.runtimeType}',
      );
      return null;
    }
    return [for (final entry in data) ?_featureState(entry)];
  }

  Iterable<String?> get availableFeatures => _features.keys;

  /// used by a provider of features to tell the repository about updates to those features.
  /// If you were storing features on your device you could use this to fill the repository before it was connected for example.
  ///
  /// [source] is where the data came from: FeatureHub by default, or e.g. a
  /// [FeatureStore] loading the features it holds. It is passed on with
  /// [rawFeatureUpdates]. A name that ends in `-store` is a store's, your own
  /// included ([isFeatureStoreSource]). Any other stands for FeatureHub.
  ///
  /// A full set replaces a held feature with a newer one. One from FeatureHub
  /// (the default [source]) also replaces a held feature that has the same key
  /// and another id, whatever their versions: the held one was deleted, and
  /// another made with its key. A feature whose id is held under another key
  /// has been renamed: it moves to its new key. With [replace], for a store that is the only
  /// source of features (see [SharedFeatureStore]), a full set replaces every
  /// held feature, whatever the versions.
  void notify(
    SSEResultState? state,
    dynamic data, {
    String source = featureHubEdgeSource,
    bool replace = false,
  }) {
    if (_making case final making?) {
      making.add(() => notify(state, data, source: source, replace: replace));
      return;
    }
    _log.fine('Data from $source is $state -> ${safeData(data)}');
    if (state != null) {
      switch (state) {
        case SSEResultState.ack:
          break;
        case SSEResultState.bye:
          // the connection is being re-established: the features held are
          // still the latest known, so readiness is unchanged (still Ready
          // once features have arrived), and nothing is broadcast
          break;
        case SSEResultState.failure:
          // once: later failures change nothing
          if (connectionFailed || _connectionFailedListeners.isClosed) break;
          _initialStateResolved = true;
          if (!_hasReceivedInitialState) {
            // before any full set of features: final
            if (_readynessState == Readyness.NotReady) {
              _setReadyness(Readyness.Failed);
            }
          } else if (_readynessState == Readyness.Ready) {
            // the features keep being resolved, but are no longer updated
            _setReadyness(Readyness.Stale);
          }
          // after the readiness broadcast (repository.connection_events)
          _connectionFailedListeners.add(_Said(true, _replacements));
          break;
        case SSEResultState.features:
          // not a list is not a full set: removing every feature not in it
          // would empty the repository
          final features = _fullSet(data);
          if (features == null) break;
          final header = clientContext.generateHeader();
          _raw(
            FeaturesReceived(
              List.unmodifiable(features),
              source,
              contextHeader: header,
            ),
          );
          final fromSource = !isFeatureStoreSource(source);
          if (fromSource) {
            _sourceSetReceived = true;
            _sourceSetsReceived++;
            _sourceContext = (header: header);
          }
          if (fromSource || replace) _sourceAnswered = true;
          final current = fromSource || replace
              ? features
              : _notOutdated(features);
          final applied = _onePerKey(current, highestVersion: fromSource);
          if (!_stoppedForGood) _fullSetsReceived++;
          // (whatever the versions: those held are the last context's)
          final newContext = _contextChanging;
          if (newContext) {
            // the new context's first features, from the source or a store:
            // as at the start, nothing is held back until the source's
            _contextChanging = false;
            _contextsReceived++;
            _initialStateResolved = false;
            _discardCaught();
          }
          if (_hasReceivedInitialState && _catchActive) {
            _catchUpdatedFeatures(applied, fromSource: fromSource);
            _caughtFullSetKeys = {
              for (final f in current) f.key,
              // (a newer update held back may have renamed one)
              for (final f in current) ?_catchReleaseStates[f.id]?.key,
            };
            // the features are held back, but they have arrived, so the
            // repository is ready (unless the source has stopped for good)
            final before = _readynessState;
            if (before == Readyness.NotReady || before == Readyness.Stale) {
              _fullSetReceived();
              _readyForCaught = _readynessState == Readyness.Ready;
            }
          } else {
            _readyForCaught = false;
            final updated = _apply(
              applied,
              fromSource: (_) => fromSource,
              replace: replace || newContext,
              // a full set: features missing from it no longer exist
              fullSetKeys: {for (final f in current) f.key},
            );
            if (updated) _featuresChanged();
            if (!_hasReceivedInitialState) {
              _checkForInvalidFeatures();
              _hasReceivedInitialState = true;
            } else if (updated) {
              _newFeatureStateAvailableListeners.add(this);
            }
            if (fromSource) _initialStateResolved = true;
            _fullSetReceived();
          }
          break;
        case SSEResultState.feature:
          final received = _featureState(data);
          if (received == null) break;
          _raw(
            FeatureReceived(
              received,
              source,
              contextHeader: clientContext.generateHeader(),
            ),
          );
          if (_contextChanging) break;
          final feature = isFeatureStoreSource(source)
              ? _notOutdated([received]).single
              : received;
          if (_catchActive) {
            _catchUpdatedFeatures([feature]);
            _caughtFullSetKeys?.add(feature.key);
          } else {
            if (_apply([feature])) {
              _featuresChanged();
              _triggerNewStateAvailable();
            }
          }
          break;
        case SSEResultState.deleteFeature:
          // only the key (and id) are needed
          final feature = _deletedFeature(data);
          if (feature == null) break;
          if (_contextChanging) {
            _raw(
              FeatureDeleted(
                feature.key,
                feature.id,
                source,
                contextHeader: clientContext.generateHeader(),
              ),
            );
            break;
          }
          // an update held back for it must not bring it back on release
          _catchReleaseStates.removeWhere((_, f) => _isDeleted(f, feature));
          _deleteFeature(feature);
          // (unless the one held back is a feature made again with its key)
          if (!_catchReleaseStates.values.any((f) => f.key == feature.key)) {
            _caughtFullSetKeys?.remove(feature.key);
          }
          _raw(
            FeatureDeleted(
              feature.key,
              feature.id,
              source,
              contextHeader: clientContext.generateHeader(),
            ),
          );
          break;
        case SSEResultState.config:
        case SSEResultState.error:
          // not repository state: config is handled by the transport layer
          break;
      }
    }
  }

  /// The feature [data] (a [FeatureState] or its JSON) deletes: only its
  /// key, and id if given, are needed.
  static ({String key, String? id})? _deletedFeature(dynamic data) {
    if (data is FeatureState) return (key: data.key, id: _idOf(data.id));
    if (data is Map && data['key'] is String) {
      final id = data['id'];
      return (key: data['key'] as String, id: _idOf(id));
    }
    _log.warning(
      'featurehub: ignoring an invalid feature deletion: ${safeFeature(data)}',
    );
    return null;
  }

  static String? _idOf(Object? id) => id is String && id.isNotEmpty ? id : null;

  void _broadcastReadynessState() {
    if (!_readynessListeners.isClosed) {
      _readynessListeners.add(_Said(_readynessState, _replacements));
    }
  }

  /// One of a full set's [features] for each key, as it can have a key twice
  /// with different ids (the feature was deleted and made again): the
  /// [highestVersion] (the last of those with the same), or just the last, as
  /// a store adds features at the end.
  static List<FeatureState> _onePerKey(
    List<FeatureState> features, {
    required bool highestVersion,
  }) {
    final byKey = <String, FeatureState>{};
    for (final f in features) {
      final other = byKey[f.key];
      if (other == null || !highestVersion || f.version >= other.version) {
        byKey[f.key] = f;
      }
    }
    return [...byKey.values];
  }

  /// A store's [features], with those that are out of date as they are held (or
  /// held back) instead (see [withoutOutdated]).
  List<FeatureState> _notOutdated(List<FeatureState> features) =>
      _sourceSetReceived
      ? withoutOutdated(features, {
          for (final f in featureStates) f.id: f,
          ..._catchReleaseStates,
        })
      : features;

  /// What a transport being made has said, meanwhile.
  List<void Function()>? _making;

  /// Runs [make], which makes the transport of a new connection. What it tells
  /// this repository meanwhile is about that connection, so it only counts
  /// once the connection has replaced any other: by calling what this returns.
  /// If [make] throws, none of it does.
  (T, void Function()) whileMaking<T>(T Function() make) {
    final outer = _making;
    final said = _making = [];
    try {
      final made = make();
      return (
        made,
        () {
          for (final say in said) {
            say();
          }
        },
      );
    } finally {
      _making = outer;
    }
  }

  /// Another connection is replacing the one that kept this up to date (it calls
  /// this): the updates held back are not released any more, as nothing of the
  /// old one's is used after it. The new one's first full set has what is
  /// current.
  ///
  /// If the old one had stopped for good ([connectionFailed],
  /// [environmentStale]) the new one has not: both are false again. The features
  /// held stay in use, and readiness stays [Readyness.Stale] until the next full
  /// set (the new one's, or a store's) makes it Ready; [Readyness.Failed] becomes
  /// [Readyness.NotReady], or Stale if a store has brought features since.
  void connectionReplaced() {
    _replacements++;
    _discardCaught();
    if (_readyForCaught && _readynessState == Readyness.Ready) {
      _setReadyness(Readyness.Stale);
    }
    _readyForCaught = false;
    if (!_stoppedForGood) return;
    // (a store's features do not count)
    if (!_sourceAnswered) _initialStateResolved = false;
    final failed = connectionFailed;
    final stale = environmentStale;
    if (_readynessState == Readyness.Failed) {
      _setReadyness(
        _hasReceivedInitialState ? Readyness.Stale : Readyness.NotReady,
      );
    }
    if (failed) _connectionFailedListeners.add(_Said(false, _replacements));
    if (stale) _environmentStaleListeners.add(_Said(false, _replacements));
  }

  void _discardCaught() {
    _catchReleaseStates.clear();
    _caughtFullSetKeys = null;
    _caughtFromSource.clear();
  }

  /// Holds [features] back, by the rules [_featureUpdate] applies them by.
  /// [fromSource]: they are a full set from the source.
  void _catchUpdatedFeatures(
    List<FeatureState> features, {
    bool fromSource = false,
  }) {
    var updatedValues = false;
    for (var f in features) {
      final held = _catchReleaseStates[f.id];
      final other = _catchReleaseStates.values
          .where((held) => held.key == f.key && held.id != f.id)
          .firstOrNull;
      final renamed = held != null && held.key != f.key;
      if (held != null && !(fromSource && renamed) && !_supersedes(f, held)) {
        continue;
      }
      if (other != null && !fromSource && !_supersedes(f, other)) continue;
      // one feature is held back for each key
      if (other != null) {
        _catchReleaseStates.remove(other.id);
        _caughtFromSource.remove(other.id);
      }
      _catchReleaseStates[f.id] = f;
      if (fromSource) _caughtFromSource.add(f.id);
      updatedValues = true;
    }

    if (updatedValues) {
      _triggerNewStateAvailable();
    }
  }

  void _checkForInvalidFeatures() {
    final missingKeys = _features.keys
        .where((k) => _features[k]!.key == null)
        .toList()
        .join(',');
    if (missingKeys.isNotEmpty) {
      _log.info('We have requests for keys that are missing: $missingKeys');
    }
  }

  void _triggerNewStateAvailable() {
    if (_hasReceivedInitialState) {
      if (!_catchActive || _catchReleaseStates.isNotEmpty) {
        _newFeatureStateAvailableListeners.add(this);
      }
    }
  }

  /// Evaluates feature [key] for [context].
  ///
  /// If the feature has rollout strategies (they are only sent for
  /// client-evaluated API keys) they are applied to [context]; otherwise the
  /// feature's value is returned as is. A registered value interceptor that
  /// matches takes precedence (unless the feature is locked and the
  /// interceptor may not override locks).
  ///
  /// [interceptors] false leaves the value interceptors out: a server SDK's snapshot store evaluates that way.
  EvaluatedFeature evaluate(
    String key, {
    StrategyContext? context,
    bool interceptors = true,
  }) {
    final fs = _features[key]?._featureState;

    final locked = fs?.l == true;
    for (final vi in interceptors ? _featureValueInterceptors : const []) {
      if (locked && !vi.allowLockOverride) continue;
      final vm = vi.match(key, fs);
      if (vm.matched) {
        return EvaluatedFeature(
          key: key,
          featureState: fs,
          value: vm.value,
          intercepted: true,
        );
      }
    }

    return fs == null
        ? EvaluatedFeature(key: key)
        : evaluateState(fs, context: context);
  }

  /// Evaluates [fs], which need not be held here (a store's own copy, say),
  /// for [context], as [evaluate] does but without value interceptors.
  EvaluatedFeature evaluateState(FeatureState fs, {StrategyContext? context}) {
    final key = fs.key;
    final strategies = fs.strategies;
    if (strategies == null || strategies.isEmpty) {
      // server-evaluated (or no strategies): the server has already applied
      // any matching strategy and reports its id in `v`
      return EvaluatedFeature(
        key: key,
        featureState: fs,
        value: fs.value,
        strategyId: fs.v,
      );
    }

    // client-evaluated: apply the strategies to the context ourselves
    final applied = applyFeature.apply(strategies, key, fs.id, context);
    return EvaluatedFeature(
      key: key,
      featureState: fs,
      value: applied.matched ? applied.value : fs.value,
      strategyId: applied.matched ? applied.strategyId : null,
      split: applied.matched && applied.split,
    );
  }

  /// The features currently known (excluding keys that have only been asked
  /// for), as delivered by the server.
  Iterable<FeatureState> get featureStates =>
      _features.values.map((h) => h._featureState).whereType<FeatureState>();

  /// returns [FeatureStateHolder] if feature key exists or [null] if the feature value is not set or does not exist
  FeatureStateHolder getFeatureState(String? key) {
    return _features.putIfAbsent(
      key,
      () => _FeatureStateBaseHolder(null, this),
    );
  }

  ///returns [FeatureStateHolder] if feature key exists or [null] if the feature value is not set or does not exist
  FeatureStateHolder feature(String? key) {
    return getFeatureState(key);
  }

  /// @param key The feature key
  /// @returns A boolean (flag) feature value or [null] if the feature does not exist.
  bool? getFlag(String key) {
    return feature(key).booleanValue;
  }

  /// @param key The feature key
  /// @returns The value of the number feature or [null]
  /// if the feature value not set or does not exist
  num? getNumber(String key) {
    return feature(key).numberValue;
  }

  /// @param key The feature key
  /// @returns The value of the string feature or [null]
  /// if the feature value not set or does not exist
  String? getString(String key) {
    return feature(key).stringValue;
  }

  /// @param key The feature key
  /// @returns The value of the json feature or [null]
  /// if the feature value not set or does not exist
  dynamic getJson(String key) {
    return feature(key).jsonValue;
  }

  bool isSet(String key) {
    return feature(key).isSet;
  }

  bool isEnabled(String key) {
    return feature(key).isEnabled;
  }

  /// @param key The feature key
  /// returns true if the feature key exists, otherwise false
  bool exists(String key) {
    return feature(key).exists;
  }

  /// In catch and release mode, feature updates are held back (and announced
  /// on [newFeatureStateAvailableStream]) until [release] is called.
  ///
  /// The mode takes effect only once the first set of features (or a failure)
  /// has arrived, so it can be switched on as soon as the repository is
  /// created: the initial features are applied, and the initial readiness is
  /// broadcast, as normal.
  bool get catchAndReleaseMode => _catchAndReleaseMode;
  set catchAndReleaseMode(bool val) {
    if (_catchAndReleaseMode && !val) {
      release(disableCatchAndRelease: true);
    } else {
      _catchAndReleaseMode = val;
    }
  }

  Readyness get readyness => _readynessState;

  Future<void> release({bool disableCatchAndRelease = false}) async {
    final fullSetKeys = _caughtFullSetKeys;
    final states = <FeatureState>[..._catchReleaseStates.values];
    final fromSource = {..._caughtFromSource};
    _discardCaught();
    _readyForCaught = false;
    final updated = _apply(
      states,
      fromSource: (f) => fromSource.contains(f.id),
      fullSetKeys: fullSetKeys,
    );
    if (updated) {
      _featuresChanged();
    }

    if (disableCatchAndRelease == true) {
      _catchAndReleaseMode = false;
    }
  }

  /// True if [incoming] replaces [held] (repository.update_rule): it is newer,
  /// or differs at the same version. A server-evaluated feature can change
  /// value, or matched strategy, without changing version when the context
  /// changes; and a feature from a store (e.g. a local file) may differ from
  /// FeatureHub's in id, type or strategies; and FeatureHub gives a renamed
  /// feature no new version.
  static bool _supersedes(FeatureState incoming, FeatureState held) =>
      incoming.version > held.version ||
      (incoming.version == held.version && !sameFeature(incoming, held));

  /// Applies [features] (at most one for each key), returning true if any
  /// changed anything. One that is [fromSource]'s full set also replaces an
  /// older feature that had its key (another id), whatever the versions. With
  /// [replace] each replaces any that differs. With [fullSetKeys], features
  /// with other keys are then removed.
  ///
  /// A feature whose id is held under another key has been renamed
  /// (repository.renamed_feature): its new key holds it, and the old one
  /// nothing, unless another of [features] has that key.
  bool _apply(
    List<FeatureState> features, {
    bool Function(FeatureState feature)? fromSource,
    bool replace = false,
    Set<String>? fullSetKeys,
  }) {
    final renamed = _heldUnderAnotherKey(features);
    // the ids of the renamed features applied, which leave their old keys
    final moved = <String>{};

    bool applies(FeatureState f) {
      final source = fromSource?.call(f) ?? false;
      final before = renamed[f.id];
      // (a full set from the source has no late update from before a rename)
      if (before != null && !source && !replace && !_supersedes(f, before)) {
        return false;
      }
      // (a holder with no feature, only asked for or removed, is the one the
      // application may hold: it takes the feature as it is)
      final held = _features[f.key]?._featureState;
      if (held == null || moved.contains(held.id)) return true;
      if (replace) return !sameFeature(f, held);
      return (source && held.id != f.id) || _supersedes(f, held);
    }

    final applied = <FeatureState>[];
    var rest = features;
    // again while features move, as each may leave a key for another
    int before;
    do {
      before = moved.length;
      final rejected = <FeatureState>[];
      for (final f in rest) {
        if (!applies(f)) {
          rejected.add(f);
          continue;
        }
        applied.add(f);
        if (renamed.containsKey(f.id)) moved.add(f.id);
      }
      rest = rejected;
    } while (moved.length > before && rest.isNotEmpty);

    final left = [for (final id in moved) ?_features[renamed[id]!.key]];
    for (final f in applied) {
      final holder = _features.putIfAbsent(
        f.key,
        () => _FeatureStateBaseHolder(null, this),
      );
      left.remove(holder);
      holder.featureState = f;
    }
    for (final holder in left) {
      holder._removed();
    }
    final missing =
        fullSetKeys != null &&
        _removeMissing({
          ...fullSetKeys,
          // a rename that was rejected changes nothing
          for (final f in rest) ?renamed[f.id]?.key,
        });
    return applied.isNotEmpty || missing;
  }

  /// By id, the features held under a key other than the one the feature
  /// with their id has in [features].
  Map<String, FeatureState> _heldUnderAnotherKey(List<FeatureState> features) {
    final keys = {
      for (final f in features)
        if (f.id.isNotEmpty) f.id: f.key,
    };
    return {
      for (final held in featureStates)
        if (keys[held.id] case final key? when key != held.key) held.id: held,
    };
  }

  /// register an interceptor, indicating whether it is allowed to override
  /// the locking coming from the server
  void registerFeatureValueInterceptor(
    bool allowLockOverride,
    FeatureValueInterceptor fvi,
  ) {
    _featureValueInterceptors.add(
      _InterceptorHolder(allowLockOverride, (key, _) => fvi(key)),
    );
  }

  /// Adds [interceptor], which then supplies the values of the features it
  /// matches. Unless [allowLockOverride] is false it also overrides locked
  /// features (as the other FeatureHub SDKs' interceptors do). It is closed
  /// when the repository shuts down.
  void addValueInterceptor(
    ValueInterceptor interceptor, {
    bool allowLockOverride = true,
  }) {
    _featureValueInterceptors.add(
      _InterceptorHolder(allowLockOverride, interceptor.matched, interceptor),
    );
  }

  /// Removes [interceptor] (without closing it).
  void removeValueInterceptor(ValueInterceptor interceptor) {
    _featureValueInterceptors.removeWhere(
      (h) => identical(h.interceptor, interceptor),
    );
  }

  /// Removes the features whose keys are not in [keys] (keys only asked
  /// for, which have no feature yet, are kept). Returns true if any were.
  /// Their holders stay, without a feature, and hear of the removal.
  bool _removeMissing(Set<String> keys) {
    final missing = [
      for (final holder in _features.values)
        if (holder._featureState case final fs? when !keys.contains(fs.key))
          holder,
    ];
    for (final holder in missing) {
      holder._removed();
    }
    return missing.isNotEmpty;
  }

  /// By id, as a feature made again with the same key has a new id and is
  /// another feature; or by key, if either has no id.
  static bool _isDeleted(FeatureState f, ({String key, String? id}) deleted) =>
      deleted.id == null || f.id.isEmpty
      ? f.key == deleted.key
      : f.id == deleted.id;

  void _deleteFeature(({String key, String? id}) feature) {
    // (all of them, as it may have been renamed since)
    final deleted = [
      for (final holder in _features.values)
        if (holder._featureState case final held?
            when _isDeleted(held, feature))
          holder,
    ];
    if (deleted.isEmpty) return;
    for (final holder in deleted) {
      holder._removed();
    }
    _featuresChanged();
  }

  /// call this to clear the repository if you are swapping environments.
  /// With no features left, readiness becomes [Readyness.NotReady]: from
  /// Ready it goes to Stale first (both are broadcast).
  void shutdownFeatures() {
    for (var f in _features.values) {
      f.shutdown();
    }
    _features.clear();
    // the next environment starts afresh: its first features are not caught,
    // and nothing caught from this one is released into it
    _hasReceivedInitialState = false;
    _initialStateResolved = false;
    _sourceSetReceived = _sourceAnswered = false;
    _sourceContext = null;
    _contextChanging = false;
    _discardCaught();
    if (_readynessState == Readyness.Ready) _setReadyness(Readyness.Stale);
    if (_readynessState == Readyness.Stale) _setReadyness(Readyness.NotReady);
  }

  /// after this method is called, the repository is not usable, create a new one.
  void shutdown() {
    _readynessListeners.close();
    _environmentStaleListeners.close();
    _connectionFailedListeners.close();
    _newFeatureStateAvailableListeners.close();
    _featuresChangedListeners.close();
    _rawUpdates.close();
    final interceptors = [..._featureValueInterceptors];
    _featureValueInterceptors.clear();
    for (final h in interceptors) {
      try {
        h.interceptor?.close();
      } catch (e, s) {
        _log.warning('A value interceptor failed to close', safeError(e), s);
      }
    }
    shutdownFeatures();
  }
}
