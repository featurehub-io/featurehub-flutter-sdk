import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_openfeatures_server_sdk/featurehub_openfeatures_server_sdk.dart'
    show featuresSha;
import 'package:logging/logging.dart';

import 'redis_commands.dart';

final _log = Logger('featurehub_redis_store');

/// The source [RedisFeatureStore] gives the features it loads (the same as
/// the TypeScript SDK's store).
const redisStoreSource = 'redis-store';

/// Keeps the features in Redis, shared by every process using the same
/// FeatureHub environment.
///
/// In a deployment with several instances (containers, serverless functions,
/// horizontally scaled services), each instance normally keeps its own copy
/// of the features. With this store they share one copy in Redis: updates
/// from FeatureHub reach every instance soon after any one of them receives
/// them, an instance starts with the stored features, and while Redis is
/// available instances keep receiving updates even if their own connection
/// to FeatureHub fails.
///
/// The keys and data are the same as every other FeatureHub SDK's Redis
/// store, so services in different languages can share them:
/// `<prefix>_<environment id>` holds the features as a JSON array and
/// `<prefix>_<environment id>_sha` a SHA-256 of their ids and versions.
/// Writes use optimistic locking (`WATCH`/`MULTI`/`EXEC`), merging by
/// version when another process wrote first, so a newer feature is never
/// replaced by an older one. A deleted feature is removed, as is one missing
/// from a full set that this process last saw in Redis (one another process
/// has added since is kept).
///
/// Only features from FeatureHub are written: not those another store (such
/// as a local YAML file) supplies.
///
/// Only client-evaluated API keys are supported: features evaluated by
/// FeatureHub for one context must not be shared with others. Redis Cluster
/// is not supported.
///
/// With `FeatureHubProvider.readOnly` it only reads, every 5 seconds unless
/// [refreshInterval] is given, and the process has no FeatureHub connection:
/// another process must keep Redis up to date. Its Redis user then only
/// needs `GET` and `MGET` (and what connecting needs).
///
/// A connection that fails is opened again when next needed.
class RedisFeatureStore implements SharedFeatureStore {
  final RedisCommands _redis;

  /// The prefix of the Redis keys.
  final String prefix;

  /// How long to wait before retrying a write that another process
  /// interrupted.
  final Duration backoff;

  /// How many times to try a write before giving up.
  final int retryUpdateCount;

  /// How often to check Redis for features written by other processes. If
  /// null, every 5 minutes, or every 5 seconds in read-only mode, where it is
  /// how long a change takes to arrive.
  final Duration? refreshInterval;

  FeatureStoreTarget? _target;
  StreamSubscription<RawFeatureUpdate>? _subscription;
  Timer? _timer;

  /// The SHA last read from Redis or written there. Null if the repository
  /// lacks something Redis has, so that the next refresh loads it.
  String? _lastSha;

  /// The features this process last read from or wrote to Redis: what a
  /// full set's missing features are judged against.
  List<FeatureState>? _lastFeatures;

  /// The features there should be in Redis, as far as this process knows: what
  /// it last read or wrote, with FeatureHub's updates since, whether or not they
  /// have reached Redis. Null until there has been a full set.
  List<FeatureState>? _known;

  /// What FeatureHub itself has sent this process, by id: a copy in Redis of the
  /// same version may be from before a rename. (One this only read there is not
  /// kept so: another process may have been sent the rename.)
  Map<String, FeatureState> _sent = const {};

  /// The features the repository has, from FeatureHub or a refresh: it is not
  /// given what other processes wrote when a write merges with it, but by the
  /// next refresh.
  List<FeatureState>? _given;

  /// What each update waiting to be written changes in [_known], in order.
  final Queue<List<FeatureState>? Function(List<FeatureState>? known)>
  _waiting = Queue();

  /// FeatureHub's features that have not reached Redis: waiting to be
  /// written, or given up. A refresh must not take them from the repository.
  List<FeatureState> _unwritten = const [];

  /// The features FeatureHub no longer has whose removal from Redis was given
  /// up: each id, with the version last seen. Until a write succeeds, a
  /// stored copy of that version or older counts as not there; a newer one
  /// has been made again.
  Map<String, int> _unremoved = const {};

  /// The features the update being written has found in Redis and is to
  /// remove: another process may have stored newer ones than this has seen.
  final List<FeatureState> _removing = [];

  /// How many of FeatureHub's updates are waiting to be written.
  int _pending = 0;
  bool _active = false;
  bool _closed = false;

  /// The last [close], which attaching again waits for.
  Future<void>? _closing;

  /// Which [attach] is current: one that was closed while loading, then
  /// replaced by another, stops there.
  int _attachment = 0;

  /// A timed refresh is waiting or running: with a slow Redis they must not
  /// build up.
  bool _refreshing = false;

  /// Redis operations run one at a time.
  Future<void> _queue = Future.value();

  /// Uses [redis] for its Redis operations (see [RedisFeatureStore.connect]).
  ///
  /// Throws an [ArgumentError] if [refreshInterval] is not more than zero.
  RedisFeatureStore(
    this._redis, {
    this.prefix = 'featurehub',
    this.backoff = const Duration(milliseconds: 500),
    this.retryUpdateCount = 10,
    this.refreshInterval,
  }) {
    final interval = refreshInterval;
    if (interval != null && interval <= Duration.zero) {
      throw ArgumentError.value(
        interval,
        'refreshInterval',
        'must be more than zero',
      );
    }
  }

  /// Connects to Redis at [host]:[port] (over TLS if [secure]), with
  /// [username]/[password] and [database] if given. Throws if Redis cannot be
  /// reached (see [RedisFeatureStore.lazy]).
  static Future<RedisFeatureStore> connect({
    String host = 'localhost',
    int port = 6379,
    bool secure = false,
    String? username,
    String? password,
    int? database,
    String prefix = 'featurehub',
    Duration backoff = const Duration(milliseconds: 500),
    int retryUpdateCount = 10,
    Duration? refreshInterval,
  }) async {
    Future<RedisCommands> open() => PackageRedisCommands.connect(
      host: host,
      port: port,
      secure: secure,
      username: username,
      password: password,
      database: database,
    );
    return RedisFeatureStore(
      ReconnectingRedisCommands(open, connected: await open()),
      prefix: prefix,
      backoff: backoff,
      retryUpdateCount: retryUpdateCount,
      refreshInterval: refreshInterval,
    );
  }

  /// Connects to the Redis described by [url]:
  /// `redis://[[username]:password@]host[:port][/database]`, or `rediss://`
  /// for TLS. Throws if Redis cannot be reached (see
  /// [RedisFeatureStore.lazy]).
  static Future<RedisFeatureStore> fromUrl(
    String url, {
    String prefix = 'featurehub',
    Duration backoff = const Duration(milliseconds: 500),
    int retryUpdateCount = 10,
    Duration? refreshInterval,
  }) async {
    final open = _opener(url);
    return RedisFeatureStore(
      ReconnectingRedisCommands(open, connected: await open()),
      prefix: prefix,
      backoff: backoff,
      retryUpdateCount: retryUpdateCount,
      refreshInterval: refreshInterval,
    );
  }

  /// As [fromUrl], but only connects once the provider attaches the store,
  /// so an unreachable Redis is logged, and tried again, instead of thrown
  /// here.
  factory RedisFeatureStore.lazy(
    String url, {
    String prefix = 'featurehub',
    Duration backoff = const Duration(milliseconds: 500),
    int retryUpdateCount = 10,
    Duration? refreshInterval,
  }) => RedisFeatureStore(
    ReconnectingRedisCommands(_opener(url)),
    prefix: prefix,
    backoff: backoff,
    retryUpdateCount: retryUpdateCount,
    refreshInterval: refreshInterval,
  );

  /// Opens connections to the Redis [url] describes.
  static Future<RedisCommands> Function() _opener(String url) {
    // (the errors leave out the URL, as it can have a password)
    try {
      return _parse(url);
    } on FormatException {
      throw ArgumentError(_invalidUrl, 'url');
    } on ArgumentError {
      throw ArgumentError(_invalidUrl, 'url');
    }
  }

  static const _invalidUrl =
      'must be a redis:// URL, with any special character in its username or '
      'password percent-encoded, and a number for its database';

  static Future<RedisCommands> Function() _parse(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'redis' && uri.scheme != 'rediss') {
      throw const FormatException();
    }
    String? username;
    String? password;
    if (uri.userInfo.isNotEmpty) {
      final colon = uri.userInfo.indexOf(':');
      if (colon < 0) {
        password = Uri.decodeComponent(uri.userInfo);
      } else {
        final user = uri.userInfo.substring(0, colon);
        username = user.isEmpty ? null : Uri.decodeComponent(user);
        password = Uri.decodeComponent(uri.userInfo.substring(colon + 1));
      }
    }
    final path = uri.path.replaceAll('/', '');
    final database = path.isEmpty ? null : int.parse(path);
    return () => PackageRedisCommands.connect(
      host: uri.host.isEmpty ? 'localhost' : uri.host,
      port: uri.hasPort ? uri.port : 6379,
      secure: uri.scheme == 'rediss',
      username: username,
      password: password,
      database: database,
    );
  }

  @override
  bool get connected => _active;

  String get _featuresKey => '${prefix}_${_target!.environmentId}';

  String get _shaKey => '${prefix}_${_target!.environmentId}_sha';

  /// Runs [operation] after every earlier one.
  Future<T> _serial<T>(Future<T> Function() operation) {
    final result = _queue.then((_) => operation());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  @override
  Future<void> attach(FeatureStoreTarget target) async {
    if (_target != null && !_closed) {
      throw StateError('RedisFeatureStore is attached to another repository');
    }
    if (target.apiKey == null) {
      _log.severe(
        'RedisFeatureStore: refusing to attach without an API key: the Redis '
        'keys are named by the environment, and only features for a '
        'client-evaluated key can be shared.',
      );
      return;
    }
    if (!target.clientEvaluated) {
      _log.severe(
        'RedisFeatureStore: refusing to attach to a server-evaluated API key. '
        'Sharing features in Redis across server-evaluated contexts would '
        'give incorrect values for different evaluation contexts.',
      );
      return;
    }

    final attachment = ++_attachment;
    if (_closed) {
      // attached again: as a new store, for a new repository
      await _closing;
      if (attachment != _attachment) return;
      _closed = false;
      _lastSha = null;
      _lastFeatures = null;
      _known = _given = null;
      _sent = const {};
      _waiting.clear();
      _unwritten = const [];
      _unremoved = const {};
      _read = _looked = _found = false;
      _seen = null;
      _fullSetSent = false;
    }
    bool current() => !_closed && attachment == _attachment;
    _target = target;
    final readOnly = target.readOnly;
    if (!readOnly) {
      _subscription = target.repository.rawFeatureUpdates.listen(_update);
    }

    try {
      await _serial(_refresh);
      // a single update came first: the stored features are loaded after it
      while (current() && _known == null && _pending > 0) {
        await _queue;
      }
      if (current()) _active = true;
    } catch (e, s) {
      _log.warning(
        'RedisFeatureStore: Redis could not be read, and will be tried again',
        safeError(e),
        s,
      );
    } finally {
      // Redis may be reached later
      if (current()) {
        _timer = Timer.periodic(
          refreshInterval ??
              (readOnly
                  ? const Duration(seconds: 5)
                  : const Duration(minutes: 5)),
          (_) => _timedRefresh(),
        );
      }
    }
  }

  /// Stops following the repository, and closes the connection to Redis. The
  /// store can be attached again, and then connects again.
  @override
  Future<void> close() => _closing = _close();

  Future<void> _close() async {
    _closed = true;
    _attachment++;
    _active = false;
    _timer?.cancel();
    _timer = null;
    await _subscription?.cancel();
    _subscription = null;
    // let pending writes finish, then release the connection
    await _queue;
    await _redis.close();
  }

  /// Checks for features written by another process.
  Future<void> refresh() => _serial(() async {
    if (!_closed) await _refresh();
  });

  Future<void> _refresh() => _target?.readOnly == true
      ? _readOnlyRefresh()
      : _read
      ? _refreshFromRedis()
      : _firstRead();

  /// Whether what FeatureHub sent before Redis was first read has been
  /// written: until then a refresh does that, and afterwards it only reads.
  bool _read = false;

  /// Whether FeatureHub's full set has still to be written for the first time:
  /// every operation tries to, until one succeeds.
  bool get _owed => !_read && _fullSetSent;

  /// Whether FeatureHub has sent a full set.
  bool _fullSetSent = false;

  /// Whether Redis has been read, and what it had taken into account: what
  /// FeatureHub's full set leaves out of that is removed, as when Redis can be
  /// read while attaching, but not what another process adds afterwards.
  bool _looked = false;

  /// Whether this process has ever read features in Redis, if only by a write
  /// that then failed.
  bool _found = false;

  /// What was read in Redis, until it is in [_known] too: if Redis is emptied
  /// meanwhile, it is written back with FeatureHub's features, so that none
  /// goes back to an older version.
  List<FeatureState>? _seen;

  Future<void> _queueRefresh() => _serial(() async {
    if (_closed) return;
    try {
      await _refresh();
      if (!_closed) _active = true;
    } catch (e, s) {
      _log.warning('RedisFeatureStore: refresh failed', safeError(e), s);
    }
  });

  void _timedRefresh() {
    if (_refreshing) return;
    _refreshing = true;
    _queueRefresh().whenComplete(() => _refreshing = false);
  }

  void _update(RawFeatureUpdate update) {
    // only FeatureHub's own features are shared: not those this store loaded,
    // nor those another store (e.g. a local YAML file) supplied
    if (isFeatureStoreSource(update.source)) return;
    final Future<bool> Function() handler;
    final List<FeatureState>? Function(List<FeatureState>? known) change;
    // what the update removes, as this process last saw it
    Iterable<FeatureState> Function() removes = () => const [];
    switch (update) {
      case FeaturesReceived(:final features):
        // (until there has been a full set, the single features that came)
        final singles = _unwritten;
        final held = _known ?? singles;
        // (these may be newer than any this process has seen in Redis)
        final seen = _leftOut(features, held);
        change = (known) => _withNewer(features, known ?? singles);
        final set = _unwritten = _withNewer(features, held);
        _fullSetSent = true;
        _sent = {
          for (final f in _withNewer(features, [..._sent.values])) f.id: f,
        };
        _sentAgain(features);
        handler = () => _processUpdates(set, received: seen);
        removes = () => [...seen, ..._leftOut(features, _lastFeatures)];
      case FeatureReceived(:final feature):
        change = (known) => known == null
            ? null
            : _withSent(_merge([feature], known), [feature]);
        _unwritten = _withSent(_merge([feature], _unwritten), [feature]);
        final earlier = _sent[feature.id];
        if (earlier == null || _version(feature) >= _version(earlier)) {
          _sent = {..._sent, feature.id: feature};
        }
        _sentAgain([feature]);
        handler = () => _storeFeatures([feature]);
      case FeatureDeleted(:final key, :final id):
        bool kept(FeatureState f) => !_isSame(f, key, id);
        final seen = [...?_known?.where((f) => !kept(f))];
        change = (known) => known?.where(kept).toList();
        _unwritten = _unwritten.where(kept).toList();
        _sent = {
          for (final f in _sent.values)
            if (kept(f)) f.id: f,
        };
        handler = () => _deleteFeature(key, id);
        removes = () => [
          ...seen,
          ...?_lastFeatures?.where((f) => !kept(f)),
          ...?_seen?.where((f) => !kept(f)),
        ];
    }
    _known = change(_known);
    _given = change(_given);
    _waiting.add(change);
    _pending++;
    _serial(() async {
      _waiting.removeFirst();
      var written = false;
      _removing.clear();
      try {
        written = await handler();
      } catch (e, s) {
        _log.warning(
          'RedisFeatureStore: unable to store $update',
          safeError(e),
          s,
        );
      }
      if (!written) _removalGivenUp([...removes(), ..._removing]);
      _pending--;
    });
  }

  /// Forgets that [features] could not be removed: FeatureHub has them.
  void _sentAgain(List<FeatureState> features) {
    if (_unremoved.isEmpty) return;
    final ids = {for (final f in features) f.id};
    _unremoved = {
      for (final MapEntry(key: id, value: version) in _unremoved.entries)
        if (!ids.contains(id)) id: version,
    };
  }

  /// Remembers that [features] could not be removed, except any FeatureHub
  /// has sent again since.
  void _removalGivenUp(Iterable<FeatureState> features) {
    final has = {for (final f in _known ?? _unwritten) f.id};
    final unremoved = {..._unremoved};
    for (final f in features) {
      if (has.contains(f.id)) continue;
      if (_version(f) > (unremoved[f.id] ?? -1)) unremoved[f.id] = _version(f);
    }
    _unremoved = unremoved;
  }

  // ---- reading

  Future<List<FeatureState>?> _readFeatures() async {
    final features = _decode(await _redis.get(_featuresKey));
    if (features != null) {
      _found = true;
      _seen = features;
    }
    return features;
  }

  /// The features in [raw], or null if there are none, or they are not a
  /// list of features.
  static List<FeatureState>? _decode(String? raw) {
    if (raw == null) return null;
    try {
      return decodeFeatureStates(jsonDecode(raw) as List);
    } catch (e) {
      _log.warning(
        'RedisFeatureStore: ignoring unreadable features (${e.runtimeType})',
      );
      return null;
    }
  }

  /// Read-only mode: loads the features if they have changed. If they are
  /// missing or unreadable, those the repository has are kept, and the next
  /// refresh looks again.
  Future<void> _readOnlyRefresh() async {
    final current = await _redis.get(_shaKey);
    if (current == null || current == _lastSha) return;
    // read together, so that they belong together
    final [sha, raw] = await _redis.getAll([_shaKey, _featuresKey]);
    if (sha == null || sha == _lastSha || _closed) return;
    final features = _decode(raw);
    if (features == null) return;
    _lastSha = sha;
    _target!.repository.notify(
      SSEResultState.features,
      features,
      source: redisStoreSource,
      // the only source, so newer than what another store has, whatever the
      // versions
      replace: true,
    );
  }

  /// Reads Redis for the first time after it was out of reach, then writes
  /// what FeatureHub sent meanwhile, whose own writes failed. If this fails
  /// too, the next refresh tries again.
  Future<void> _firstRead() async {
    // let any update the repository already has arrive: its own write follows
    await Future<void>.delayed(Duration.zero);
    if (_pending > 0 || !_fullSetSent) {
      await _refreshFromRedis();
      if (_pending > 0 || _closed) return;
      final owed = _unwritten.isNotEmpty || _unremoved.isNotEmpty;
      if (!owed || await _storeFeatures(_unwritten)) _read = true;
      return;
    }

    // as if the full set had just arrived
    final known = _known!;
    _removing.clear();
    var written = false;
    try {
      written = await _processUpdates(known);
    } finally {
      if (!written) {
        _removalGivenUp([..._leftOut(known, _lastFeatures), ..._removing]);
      }
    }
    // with what other processes have added
    if (written && _pending == 0 && !_closed) await _refreshFromRedis();
  }

  /// Loads what another process has written. This only reads: what Redis has
  /// lost is written by FeatureHub's next update, as this process may hold
  /// features that have since been deleted.
  Future<void> _refreshFromRedis() async {
    if (_target == null) return;
    final sha = await _redis.get(_shaKey);
    if (sha == null) {
      // (what another process adds from now on is not to be removed)
      _looked = true;
      return _fill();
    }
    if (sha == _lastSha) return;
    final features = await _readFeatures();
    // the next refresh looks again: once repaired, they can have the same SHA
    if (features == null) return;
    _lastFeatures = features;
    // the repository tells its listeners of an update asynchronously: let
    // any it already has arrive (nothing else can before the notify below)
    await Future<void>.delayed(Duration.zero);
    // these would replace FeatureHub's newer features. Writing those finds
    // whether Redis has anything the repository does not
    if (_pending > 0) {
      // with no full set yet, the repository is still waiting for these
      if (_known == null) _queueRefresh();
      return;
    }
    _settle(features);
    final known = _known = _given = _asSent(
      _merge(_unwritten, _withoutUnremoved(features)),
    );
    _seen = null;
    _looked = true;
    _target!.repository.notify(
      SSEResultState.features,
      known,
      source: redisStoreSource,
    );
    _lastSha = sha;
  }

  /// Redis has no features. If it never has had any, as far as this process
  /// knows, because the write of FeatureHub's full set was given up, the set is
  /// written as it is by now. (Once this process has read some there, or
  /// written them, writing them again could bring back one deleted since.)
  Future<void> _fill() async {
    if (!_read || !_fullSetSent || _found || _lastFeatures != null) return;
    // let any update the repository already has arrive: it writes them all
    await Future<void>.delayed(Duration.zero);
    if (_pending > 0 || _closed) return;
    await _storeFeatures(_known!);
  }

  // ---- merging

  static int _version(FeatureState f) => f.version;

  /// [stored] (what Redis holds) with [incoming] applied: each incoming
  /// feature replaces an older copy (or is added), and the features with an
  /// id in [removed] are dropped. A feature only in Redis, which another
  /// process wrote, is kept.
  static List<FeatureState> _merge(
    List<FeatureState> incoming,
    List<FeatureState> stored, {
    Set<String> removed = const {},
  }) {
    final merged = {
      for (final f in stored)
        if (!removed.contains(f.id)) f.id: f,
    };
    for (final f in incoming) {
      final existing = merged[f.id];
      if (existing == null || _version(f) > _version(existing)) {
        merged[f.id] = f;
      }
    }
    return merged.values.toList();
  }

  /// [features], with those FeatureHub has sent this process at the same version
  /// as it sent them.
  List<FeatureState> _asSent(List<FeatureState> features) =>
      _withSent(features, _sent.values);

  /// [features], with those that [sent] has at the same version as they are
  /// there. FeatureHub renames a feature, or changes its type, without giving
  /// it a new version, so Redis may still have it as it was.
  static List<FeatureState> _withSent(
    List<FeatureState> features,
    Iterable<FeatureState> sent,
  ) {
    final byId = {for (final f in sent) f.id: f};
    return [
      for (final f in features)
        if (byId[f.id] case final s? when _version(s) == _version(f)) s else f,
    ];
  }

  /// A full [set] of FeatureHub's, with those that [held] has at a newer
  /// version in place of its own: it can be out of date (from a cache, say),
  /// and the repository keeps the newer ones too. One with another key has been
  /// renamed, and is the set's.
  static List<FeatureState> _withNewer(
    List<FeatureState> set,
    List<FeatureState> held,
  ) {
    final byId = {for (final f in held) f.id: f};
    return [
      for (final f in set)
        if (byId[f.id] case final h?
            when h.key == f.key && _version(h) > _version(f))
          h
        else
          f,
    ];
  }

  /// By id if there is one: a feature made again with the same key has a new
  /// id, and is another feature.
  static bool _isSame(FeatureState f, String key, String? id) =>
      id != null ? f.id == id : f.key == key;

  /// Forgets the unwritten features that Redis, holding [stored], now has
  /// (or has newer versions of).
  void _settle(List<FeatureState> stored) {
    final versions = {for (final f in stored) f.id: _version(f)};
    _unwritten = [
      for (final f in _unwritten)
        if ((versions[f.id] ?? -1) < _version(f)) f,
    ];
  }

  /// [stored] without the features whose removal was given up.
  List<FeatureState> _withoutUnremoved(List<FeatureState> stored) => [
    for (final f in stored)
      if (_version(f) > (_unremoved[f.id] ?? -1)) f,
  ];

  // ---- writing

  /// Redis now holds [features], with this [sha].
  void _stored(List<FeatureState> features, String sha) {
    _read = true;
    _lastFeatures = features;
    _seen = null;
    _settle(features);
    _unremoved = const {};
    // merged with what another process wrote, they are what to write again if
    // Redis loses them, with FeatureHub's updates that are not there yet
    var known = _asSent(_merge(_unwritten, features));
    for (final change in _waiting) {
      known = change(known)!;
    }
    _known = known;
    // they may not be what the repository has: the next refresh then loads them
    final given = _given;
    _lastSha = given != null && featuresSha(given) == sha ? sha : null;
  }

  /// Writes [incoming] (and removes [removed]) into what Redis holds,
  /// merging with whatever another process wrote, and retrying when one
  /// writes meanwhile.
  ///
  /// When Redis holds no readable features, all those this process has are
  /// written, or nothing if it has had no full set: a feature written alone
  /// would be loaded by every other process as the whole set.
  ///
  /// The features in [received] that Redis holds are removed too, but for
  /// newer copies, which have been made again.
  ///
  /// Returns false if the write was given up.
  Future<bool> _storeFeatures(
    List<FeatureState> incoming, {
    Set<String> removed = const {},
    List<FeatureState> received = const [],
  }) async {
    final leftOut = {for (final f in received) f.id: _version(f)};
    for (var attempt = 0; attempt < retryUpdateCount; attempt++) {
      await _redis.watch(_shaKey);
      final bool written;
      final List<FeatureState> toWrite;
      final String sha;
      try {
        final current = await _redis.get(_shaKey);
        final stored = current == null ? null : await _readFeatures();
        if (!_looked) {
          _looked = true;
          if (stored != null) _lastFeatures = stored;
        }
        if (_owed) {
          // as if FeatureHub's full set had just arrived
          incoming = _known!;
          removed = {
            ...removed,
            for (final f in _leftOut(incoming, _lastFeatures)) f.id,
          };
        }
        final seen = stored ?? _seen ?? const <FeatureState>[];
        final gone = {
          ...removed,
          for (final f in seen)
            if (_version(f) <= (leftOut[f.id] ?? -1)) f.id,
        };
        _removing.addAll([
          for (final f in seen)
            if (gone.contains(f.id)) f,
        ]);
        final known = _known;
        final base =
            stored ??
            (known == null ? _lastFeatures : _asSent(_merge(known, seen)));
        if (base == null) {
          // the next full set from FeatureHub writes them all
          await _redis.unwatch();
          _log.fine(
            'RedisFeatureStore: Redis holds no features; waiting for a full '
            'set before writing',
          );
          return true;
        }
        toWrite = _merge(incoming, _withoutUnremoved(base), removed: gone);
        sha = featuresSha(toWrite);

        // (the SHA can outlive the features it is for)
        if (stored != null && current == sha) {
          // nothing to change (ours are the same, or all older)
          await _redis.unwatch();
          _stored(toWrite, sha);
          return true;
        }

        written = await _redis.setAll({
          _shaKey: sha,
          _featuresKey: jsonEncode(toWrite.map((f) => f.toJson()).toList()),
        });
      } catch (_) {
        // the connection must not be left watching
        await _redis.unwatch().catchError((_) {});
        rethrow;
      }
      if (written) {
        _stored(toWrite, sha);
        return true;
      }

      // another process wrote in between: try again
      await Future<void>.delayed(backoff);
    }

    _log.severe(
      'RedisFeatureStore: giving up writing after $retryUpdateCount '
      'attempts',
    );
    return false;
  }

  /// Those of [held] that a full set of [features] leaves out.
  static List<FeatureState> _leftOut(
    List<FeatureState> features,
    List<FeatureState>? held,
  ) {
    final ids = {for (final f in features) f.id};
    return [...?held?.where((f) => !ids.contains(f.id))];
  }

  /// A full set: the features this process last saw in Redis that it leaves
  /// out no longer exist (one another process added since is not among them,
  /// so it is kept), nor do those this process has [received] from FeatureHub,
  /// which another process may have stored.
  Future<bool> _processUpdates(
    List<FeatureState> features, {
    List<FeatureState> received = const [],
  }) => _storeFeatures(
    features,
    removed: {for (final f in _leftOut(features, _lastFeatures)) f.id},
    received: received,
  );

  /// FeatureHub deleted the feature: it is removed by its id (or, without
  /// one, by its key), so a feature made again with the key is not. If Redis
  /// has lost its features, the rest are written.
  Future<bool> _deleteFeature(String key, String? id) async {
    final stored = await _readFeatures();
    final removed = {
      for (final f
          in stored ?? _seen ?? _lastFeatures ?? const <FeatureState>[])
        if (_isSame(f, key, id)) f.id,
    };
    if (stored != null) {
      if (removed.isEmpty && !_owed) return true;
      // the write may fail before it reads them again
      _removing.addAll(stored.where((f) => removed.contains(f.id)));
    }
    return _storeFeatures(const [], removed: removed);
  }
}
