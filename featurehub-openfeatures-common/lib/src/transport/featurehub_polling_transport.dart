import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:featurehub_client_api/api.dart';
import 'package:logging/logging.dart';
import 'package:openapi_dart_common/openapi.dart';

import '../repository.dart';
import 'api_keys.dart';
import 'edge_request.dart';
import 'exact_uri.dart';
import 'featurehub_transport.dart';
import 'polling_limits.dart';
import 'polling_transport.dart';
import 'safe_text.dart';

final _log = Logger('FeatureHub');

/// Polls FeatureHub Edge for an environment's features
/// (`GET <host>/features?apiKey=...&contextSha=...&sdk_version=2`), and loads
/// them into a repository: the
/// HTTP client behind [FeatureHubPollingTransport].
///
/// - `200`: the features, as a full set.
/// - `236`: the last features: the environment is stale
///   ([ClientFeatureRepository.markEnvironmentStale]), and no further
///   requests are made.
/// - Any 4xx: the API key is rejected; the repository is marked failed and
///   no further requests are made.
/// - Anything else (5xx, network errors, timeouts) is thrown, and a later
///   request may succeed.
///
/// The environments' `pollInterval` in a `200` or `236` body replaces the poll
/// interval: the smallest of at least 5 seconds (any below is ignored); with
/// none, the configured interval applies again. No other response changes
/// it, and the `Cache-Control` header is never read for it (it is for HTTP
/// caches). For a
/// server-evaluated key the repository's client context is sent as the
/// `x-featurehub` header, and a response to a request sent before the
/// context changed is dropped.
class FeatureHubRestClient {
  final List<String> _apiKeys;
  final bool _clientEvaluated;
  final FeatureServiceApi _api;

  /// The host's own query string, sent before the SDK's parameters.
  final String _hostQuery;
  final ClientFeatureRepository _repository;
  String? xFeatureHubHeader;

  /// How many times the context has changed: a request made before a change is
  /// for an earlier context, even if the context has changed back since.
  int get _changes => _clientEvaluated ? 0 : _repository.clientContext.changes;

  /// The requests being made, and the context each is for: a change of
  /// context cancels them.
  final _sent = <SupersededRequest, int>{};
  bool _deadConnection = false;
  bool _closed = false;
  DateTime _cacheTimeout;

  /// The configured poll interval.
  final Duration _configured;

  /// How long a response is fresh: the poll interval, or FeatureHub's
  /// pollInterval that replaced it.
  Duration _freshFor;

  /// The longest a request may take, from sending it to reading the whole
  /// response. A request that takes longer throws a [TimeoutException]. Null
  /// waits indefinitely, but [request] itself stops waiting after 10 seconds
  /// with a server-evaluated key.
  final Duration? requestTimeout;

  /// Headers sent with every request, for example for a proxy or gateway.
  final Map<String, String> headers;

  /// [timeout] is the polling interval in seconds ([interval], if given,
  /// replaces it). [connectTimeout] limits how
  /// long establishing a connection may take, and [requestTimeout] how long a
  /// whole request may take (see [FeatureHubRestClient.requestTimeout]); both
  /// default to waiting indefinitely.
  ///
  /// [dio] makes the requests, for example one configured with a proxy; by
  /// default one is created with [connectTimeout] (which does not apply to a
  /// [dio] given).
  FeatureHubRestClient(
    String host,
    List<String> apiKeys,
    ClientFeatureRepository repository, {
    int timeout = 360,
    Duration? interval,
    Duration? connectTimeout,
    Duration? requestTimeout,
    Map<String, String> headers = const {},
    Dio? dio,
  }) : this._(
         EdgeHost(host),
         apiKeys,
         repository,
         timeout: timeout,
         interval: interval,
         connectTimeout: connectTimeout,
         requestTimeout: requestTimeout,
         headers: headers,
         dio: dio,
       );

  FeatureHubRestClient._(
    EdgeHost host,
    this._apiKeys,
    this._repository, {
    required int timeout,
    required Duration? interval,
    required Duration? connectTimeout,
    required this.requestTimeout,
    required this.headers,
    required Dio? dio,
  }) : _clientEvaluated = isClientEvaluatedKeys(_apiKeys),
       _hostQuery = host.query,
       _api = FeatureServiceApi(
         ApiClient(
           basePath: host.base,
           apiClientDelegate: DioClientDelegate(
             ExactUriDio(
               dio ??
                   Dio(
                     BaseOptions(
                       connectTimeout: connectTimeout,
                       receiveTimeout: requestTimeout,
                     ),
                   ),
             ),
           ),
         ),
       ),
       _configured = interval ?? Duration(seconds: timeout),
       _freshFor = interval ?? Duration(seconds: timeout),
       _cacheTimeout = DateTime.now()
           .subtract(Duration(seconds: 1)) // allow for immediate polling
           {
    // with client-evaluated keys the server sends every strategy and they are
    // applied locally, so the context is never sent to the server
    if (!_clientEvaluated) {
      _repository.clientContext.restrictToOneUser();
      _repository.clientContext.registerChangeHandler((header) async {
        xFeatureHubHeader = header;
        // (its answer would be ignored, and the new context's request may be
        // waiting for it)
        for (final MapEntry(key: request, value: context) in [
          ..._sent.entries,
        ]) {
          if (context != _changes) request.cancel();
        }
      });
    }
  }

  /// True if the API keys are client-evaluated (contain `*`): the server sends
  /// each feature's rollout strategies and they are evaluated locally.
  bool get clientEvaluated => _clientEvaluated;

  Duration? _serverInterval;

  /// The polling interval FeatureHub asked for in its last full response
  /// (its environments' `pollInterval`), which replaces the configured one;
  /// null if it asked for none.
  Duration? get serverPollInterval => _serverInterval;

  int _requestsMade = 0;

  /// How many requests have been sent.
  int get requestsMade => _requestsMade;

  bool get isConnectionDead => _deadConnection;
  int get timeoutInSeconds => _freshFor.inSeconds;
  DateTime get whenNextPollAllowed => _cacheTimeout;

  void success(List<FeatureEnvironmentCollection> environments) {
    final states = <FeatureState>[];
    for (var e in environments) {
      for (var f in e.features) {
        f.environmentId = e.id;
      }
      states.addAll(e.features);
    }

    _repository.notify(SSEResultState.features, states);
  }

  /// The features in a FeatureHub polling response body (decoded JSON): an
  /// array of environments, each an object with a `features` array (absent
  /// or null means none). Together they are one full set, with each
  /// feature's `environmentId` filled in from its environment. A null
  /// environment is skipped; features that are not valid are left for the
  /// repository to skip.
  ///
  /// Throws a [FormatException] for anything else, which only something
  /// between the SDK and Edge (a proxy, a gateway) or a fault sends: a top
  /// level that is not an array, an environment that is not an object, or
  /// `features` that is not an array.
  static List<Object?> featuresFromEnvironments(Object? body) {
    if (body is! List) {
      throw FormatException(
        'FeatureHub features are not an array of environments: '
        '${body.runtimeType}',
      );
    }
    final features = <Object?>[];
    for (final environment in body) {
      if (environment == null) continue;
      if (environment is! Map) {
        throw FormatException(
          'FeatureHub sent an environment that is not an object: '
          '${environment.runtimeType}',
        );
      }
      final states = environment['features'];
      if (states == null) continue;
      if (states is! List) {
        throw FormatException(
          'FeatureHub sent features that are not an array: '
          '${states.runtimeType}',
        );
      }
      final id = environment['id'];
      for (final f in states) {
        features.add(
          f is Map && id is String && f['environmentId'] == null
              ? {...f, 'environmentId': id}
              : f,
        );
      }
    }
    return features;
  }

  /// The polling interval [body]'s environments ask for (each
  /// FeatureEnvironmentCollection's `pollInterval`, whole seconds): the
  /// smallest of at least [minServerPollInterval], or null if there is none.
  static Duration? pollIntervalOf(Object? body) {
    if (body is! List) return null;
    Duration? smallest;
    for (final environment in body) {
      if (environment is! Map) continue;
      final seconds = environment['pollInterval'];
      if (seconds is! num || seconds != seconds.truncate()) continue;
      final interval = Duration(seconds: seconds.toInt());
      if (interval < minServerPollInterval) continue;
      if (smallest == null || interval < smallest) smallest = interval;
    }
    return smallest;
  }

  /// Applies FeatureHub's [requested] interval (null: back to the
  /// configured one).
  void _applyServerInterval(Duration? requested) {
    _serverInterval = requested;
    _freshFor = requested ?? _configured;
  }

  /// Loads the features in [response]. The next poll is allowed the timeout
  /// after [requestedAt] (when the request was made; by default now).
  ///
  /// If [isCurrent] returns false once the body has been read (the request
  /// timed out, or the context changed meanwhile), nothing is loaded.
  Future<void> decodeResponse(
    ApiResponse response, {
    DateTime? requestedAt,
    bool Function()? isCurrent,
  }) async {
    if (response.statusCode == 200 || response.statusCode == 236) {
      final body = response.body;
      if (body == null) {
        throw const FormatException('FeatureHub sent no features');
      }
      final text = await utf8.decodeStream(body);
      if (isCurrent != null && !isCurrent()) return;
      final decoded = jsonDecode(text);
      final features = featuresFromEnvironments(decoded);
      // only from a body with features: a 304, 4xx or 5xx (perhaps from a
      // proxy or gateway) never changes how often clients poll
      _applyServerInterval(pollIntervalOf(decoded));
      _loaded = true;
      _heldHeader = xFeatureHubHeader;
      _repository.notify(SSEResultState.features, features);

      if (response.statusCode == 236) {
        // the last features: stop polling, and report the environment stale
        _deadConnection = true;
        _repository.markEnvironmentStale();
      }
    } else if (_isRejection(response.statusCode)) {
      _rejected(response.statusCode);
    }

    // from when the request was made, so a poll every timeout is allowed
    if (_freshFor > Duration.zero) {
      _cacheTimeout = (requestedAt ?? DateTime.now()).add(_freshFor);
    }
  }

  /// A 4xx response: FeatureHub has rejected the API key (or the environment
  /// does not exist), so asking again will not help.
  static bool _isRejection(int status) => status >= 400 && status < 500;

  /// Marks the repository failed and stops further requests.
  void _rejected(int status) {
    _log.warning(
      'featurehub: the API key was rejected ($status); no further requests '
      'will be made.',
    );
    _deadConnection = true;
    _repository.notify(SSEResultState.failure, null);
  }

  /// Requests the features, unless the previous response is still fresh
  /// (see [whenNextPollAllowed]) or [force] is true.
  ///
  /// A 4xx response means FeatureHub has rejected the API key: the repository
  /// is marked failed, [isConnectionDead] becomes true and no further
  /// requests are made (this does not throw). Other errors, such as network
  /// errors, 5xx responses and timeouts, are thrown and a later request may
  /// succeed.
  ///
  /// With a server-evaluated key, if the context changes before the features
  /// arrive (readiness is [Readyness.Stale] until they do), this waits for the newest context's features (or its request's
  /// error) instead, as the earlier ones are not used. It waits for at most
  /// [requestTimeout], or 10 seconds if that is null, then throws a
  /// [TimeoutException]; without a [requestTimeout] the request goes on, and
  /// its features are used if they arrive later.
  Future<ClientFeatureRepository> request({bool force = false}) async {
    if (_clientEvaluated) {
      await _send(force: force);
      return _repository;
    }
    final limit = requestTimeout ?? directRequestLimit;
    await _requestNewest(force).timeout(
      limit,
      onTimeout: () => throw TimeoutException(
        'FeatureHub did not send the features within $limit',
        limit,
      ),
    );
    return _repository;
  }

  /// Makes no more requests, and drops the answer to one being made: another
  /// connection may have replaced this one.
  void close() => _closed = true;

  /// Whether features have been loaded, and the context they were for.
  bool _loaded = false;
  String? _heldHeader;

  /// The last request sent, and the context it was for ([_changes]).
  ({int context, Future<void> done})? _newest;

  /// Requests the features and, as long as the context has changed by the
  /// time they come, waits for the newest one's: from the request already
  /// made for it, or else from another.
  Future<void> _requestNewest(bool force) async {
    var context = _changes;
    var done = _send(force: force, direct: true);
    while (true) {
      try {
        await done;
      } catch (_) {
        if (context == _changes) rethrow;
      }
      if (_deadConnection || context == _changes) return;
      context = _changes;
      final newest = _newest;
      done = newest != null && newest.context == context
          ? newest.done
          : _send(force: true, direct: true);
    }
  }

  /// Makes one request, for the context as it is now, unless the features are
  /// still fresh (when not [force]d). Its response is dropped if the context
  /// changes meanwhile. If it is [direct] (not a connection's, which does it
  /// itself), readiness is Stale until a changed context's features arrive.
  Future<void> _send({bool force = false, bool direct = false}) {
    if (_deadConnection ||
        _closed ||
        !force && DateTime.now().isBefore(_cacheTimeout)) {
      return Future.value();
    }
    if (direct && _loaded && xFeatureHubHeader != _heldHeader) {
      _repository.contextChanging();
    }
    final done = _fetch();
    _newest = (context: _changes, done: done);
    return done;
  }

  Future<void> _fetch() => withSafeErrors(_get);

  Future<void> _get() async {
    _requestsMade++;

    final sentHeader = xFeatureHubHeader;
    final context = _changes;
    bool sameContext() => _changes == context;
    final request = SupersededRequest();
    final options = Options(
      headers: {
        ...withoutProtocolHeaders(headers),
        'x-featurehub': ?sentHeader,
      },
      extra: {cancelTokenExtra: request.token},
    );

    // added to break any caching if we change the header on the client side
    final sha = contextShaOf(sentHeader);

    final requestedAt = DateTime.now();
    // a request that timed out is abandoned, but its response may still
    // arrive, perhaps after a later request's: it must not be loaded then
    var timedOut = false;
    // the context changed while this was in flight: its features are the
    // previous context's, and the forced request the change made (queued
    // behind this one) brings the new context's
    bool isCurrent() => !timedOut && !_closed && sameContext();

    Future<void> fetch() async {
      try {
        final response = await _api.apiDelegate.getFeatureStates(
          _apiKeys,
          options: options,
          contextSha: sha,
          sdkVersion: edgeSdkVersion,
          hostQuery: _hostQuery,
        );
        if (!isCurrent()) {
          await response.body?.drain<void>();
          return;
        }
        await decodeResponse(
          response,
          requestedAt: requestedAt,
          isCurrent: isCurrent,
        );
      } on ApiException catch (e) {
        // the client throws for error statuses
        if (!_isRejection(e.code)) rethrow;
        // (of an earlier context's request: the new one's finds out for
        // itself, as nothing of an earlier context's is used)
        if (isCurrent()) _rejected(e.code);
      }
    }

    final limit = requestTimeout;
    _sent[request] = context;
    try {
      final done = request.unlessCancelled(fetch());
      if (limit == null) {
        await done;
      } else {
        await done.timeout(
          limit,
          onTimeout: () {
            timedOut = true;
            throw TimeoutException(
              'FeatureHub did not respond within $limit',
              limit,
            );
          },
        );
      }
    } finally {
      _sent.remove(request);
    }
  }
}

/// Polls FeatureHub Edge, actively or passively (see [PollingTransport]),
/// through a [FeatureHubRestClient]: the transport a connection with a
/// host and an API key uses for [FeatureHubUpdateMode.activePolling] and
/// [FeatureHubUpdateMode.passivePolling].
class FeatureHubPollingTransport extends PollingTransport {
  /// The client making the requests.
  final FeatureHubRestClient client;

  /// Polls [FeatureHubTransportTarget.host] with
  /// [FeatureHubTransportTarget.apiKey], which must both be set; passively for
  /// [FeatureHubUpdateMode.passivePolling], otherwise actively.
  FeatureHubPollingTransport(FeatureHubTransportTarget target)
    : client = FeatureHubRestClient(
        _required(target.host, 'host'),
        [_required(target.apiKey, 'apiKey')],
        target.repository,
        interval: target.pollInterval,
        connectTimeout: target.connectTimeout,
        requestTimeout: target.requestTimeout,
        headers: target.headers,
        dio: target.dio,
      ),
      super(
        target.repository,
        target.pollInterval,
        active: target.mode != FeatureHubUpdateMode.passivePolling,
      );

  static String _required(String? value, String name) {
    if (value == null) {
      throw ArgumentError('Polling FeatureHub requires a $name', name);
    }
    return value;
  }

  @override
  // one request: a connection's context change waits for the newest context
  // itself, and requests are made one at a time
  Future<void> fetch({bool force = false}) => client._send(force: force);

  @override
  Future<void> close() {
    client.close();
    return super.close();
  }

  @override
  int get requestsMade => client.requestsMade;

  @override
  bool get isDead => client.isConnectionDead;

  /// FeatureHub's pollInterval, if it gave one, else the interval (with an
  /// interval of zero, there is no next poll, whatever pollInterval says).
  @override
  Duration get currentInterval => client.serverPollInterval ?? interval;
}
