import 'dart:async';
import 'dart:io' show Platform;

import 'package:dio/dio.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
// test mode is not part of common's API, so applications cannot reach it
// ignore: implementation_imports
import 'package:featurehub_openfeatures_common/src/transport/polling_limits.dart'
    show enablePollingTestMode, minPollingInterval, pollingTestModeRequested;
import 'package:featurehub_sse_client/featurehub_sse_client.dart'
    show ReconnectPolicy;
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:openfeature_dart_server_sdk/evaluation_context.dart';
import 'package:openfeature_dart_server_sdk/feature_provider.dart';
import 'package:openfeature_dart_server_sdk/provider_capabilities.dart';
import 'package:openfeature_dart_server_sdk/provider_lifecycle.dart';

import 'environment.dart';

final _log = Logger('featurehub_openfeature_server');

/// The FeatureHub provider for the OpenFeature Dart server SDK.
///
/// The provider keeps the whole feature bundle of one FeatureHub environment
/// in a local repository, kept up to date by streaming (the default), polling
/// or passive refresh, and resolves every flag from it: there is never a
/// network call per flag.
///
/// - **Client-evaluated API keys** (containing `*`, recommended for servers):
///   every feature's rollout strategies are delivered, and each resolution is
///   evaluated locally against its own evaluation context, so concurrent
///   requests for different users are independent.
/// - **Server-evaluated API keys**: FeatureHub Edge evaluates the bundle for a
///   single context: **one user, one provider and one context**. Never use a
///   provider for more than one user: the first resolution (or a context with
///   a `targetingKey` at initialization) says who the user is, and one for
///   another user returns its default with `INVALID_CONTEXT`. On a server it is intended for
///   single-user batch processes and the like, and a server handling many
///   users needs a client-evaluated key. A resolution with a different context
///   changes the provider's context: it, and every resolution after it, waits
///   (up to [waitForReady]) for the new context's features, and no resolution
///   is made from the previous context's. If they do not arrive in time, the
///   resolutions waiting for that context return their default values with
///   `PROVIDER_NOT_READY`, and the next waits for them again. Another context
///   read meanwhile is asked for after that, and has [waitForReady] of its own,
///   so its resolutions can take longer. A listener must not wait for a
///   resolution, though it may start one.
///
/// With a [featuresUrl] instead of a host and API key, the provider never
/// connects to FeatureHub: it polls (or passively refreshes) the features from
/// another server's API (see [FeatureSnapshotClient]). By default no context
/// is sent: the server gives the features with their rollout strategies, and
/// each resolution evaluates them against its own context, as for a
/// client-evaluated key. With [sendContext] the server evaluates them for one
/// context, as for a server-evaluated key. With none of these the features
/// come from the [stores] alone.
///
/// [FeatureHubProvider.readOnly] gets the features of an environment from a
/// store that processes share, such as Redis, without connecting to
/// FeatureHub.
///
/// The OpenFeature `targetingKey` is FeatureHub's `userkey`; see
/// [mapEvaluationContext] for how other attributes are mapped.
class FeatureHubProvider
    implements Provider, ProviderInitialization, ProviderShutdown {
  /// The FeatureHub Edge URL, e.g. `https://edge.example.com`, or null if
  /// the provider does not connect to FeatureHub.
  final String? host;

  /// The environment's SDK API key, or null if the provider does not connect
  /// to FeatureHub.
  final String? apiKey;

  /// Another server's features API, polled instead of FeatureHub (see
  /// [FeatureSnapshotClient]), or null.
  final String? featuresUrl;

  /// With a [featuresUrl] or a [transportFactory] (and no API key): true to
  /// send the evaluation context, so the source evaluates the features for
  /// it (serving a single context, as a server-evaluated key does); false
  /// (the default) to evaluate their rollout strategies locally for each
  /// resolution.
  final bool sendContext;

  /// Headers sent with every request, for example for a proxy, gateway or
  /// authentication: to FeatureHub (streaming and polling) and to
  /// [featuresUrl]. A [transportFactory]'s transport is given them too.
  final Map<String, String> headers;

  /// Makes the polling requests (to FeatureHub or [featuresUrl]), for example
  /// configured with a proxy. By default one is created.
  final Dio? dio;

  /// Makes the streaming connections, for example configured with a proxy.
  /// By default one is created.
  ///
  /// One that adds headers itself must not add `x-featurehub` or
  /// `Last-Event-ID`: they are the SDK's own, and it cannot remove them.
  final http.Client? httpClient;

  /// Creates your own transport, replacing the built-in ones: over
  /// WebSockets, another SSE client, or anything else (see
  /// [FeatureHubTransport] for what it has to do).
  final FeatureHubTransportFactory? transportFactory;

  final FeatureHubUpdateMode mode;

  /// For [FeatureHubUpdateMode.activePolling], how often to poll; for
  /// [FeatureHubUpdateMode.passivePolling], how old the features may get before a
  /// resolution refreshes them. Null when streaming.
  final Duration? pollInterval;

  /// How long initialization waits for features, and, for server-evaluated
  /// keys, how long resolutions wait for a new context's features. That starts
  /// when the context is asked for: a resolution that has to wait for an earlier
  /// context first can take longer.
  final Duration waitForReady;

  /// How streaming reconnects: by default [defaultReconnectPolicy] (3s
  /// after a network error, 30s after a 5xx, doubling each consecutive
  /// failure up to 5 minutes; a 4xx stops). Every value is configurable.
  final ReconnectPolicy reconnectPolicy;

  /// How long establishing an HTTP connection may take (null: indefinitely).
  final Duration? connectTimeout;

  /// How long a polling request may take, or how long a streaming connection
  /// attempt waits for the stream to open (null: indefinitely). A streaming
  /// attempt that times out is retried according to [reconnectPolicy].
  final Duration? requestTimeout;

  /// How long an open streaming connection may go without data before it is
  /// dropped and reconnected (null: indefinitely). FeatureHub may send
  /// nothing for up to 5 minutes, so it should be longer.
  final Duration? readTimeout;

  /// True if features are evaluated locally for each context: [apiKey] is
  /// client-evaluated, a [featuresUrl] or [transportFactory] is used without
  /// [sendContext], or the features come from the stores alone.
  final bool clientEvaluated;

  /// Stores that keep a copy of the features (see [FeatureStore]),
  /// attached before connecting to FeatureHub, so the features they hold are
  /// available straight away.
  final List<FeatureStore> stores;

  /// Interceptors that supply feature values in place of FeatureHub's (see
  /// [ValueInterceptor]), for example local overrides during development. The first
  /// that matches a feature supplies its value; they also override locked
  /// features. They are closed when the provider shuts down, after which it
  /// cannot be initialized again.
  final List<ValueInterceptor> interceptors;

  /// True in read-only mode: see [FeatureHubProvider.readOnly].
  final bool readOnly;

  /// True once [shutdownProvider] has closed the stores and interceptors:
  /// the provider cannot be initialized again.
  bool _shutDown = false;

  final FeatureHubConnection Function(FeatureHubProvider provider)?
  _connectionFactory;

  // synchronous, as OpenFeature requires the READY/ERROR event to be delivered
  // before initializeProvider returns
  final _events = StreamController<ProviderLifecycleEvent>.broadcast(
    sync: true,
  );
  FeatureHubConnection? _connection;

  /// Read-only mode: waits for features after initialization timed out.
  StreamSubscription<Readyness>? _lateReady;
  ProviderStateTracker? _tracker;
  bool _ready = false;

  /// The passive refresh in progress, if any, and for how long.
  Future<void>? _refresh;
  final _refreshing = Stopwatch();

  /// Serialises server-evaluated resolutions, so the provider has one active
  /// context at a time (see the class documentation).
  Future<void> _lock = Future.value();

  /// The resolutions that wait for each context (by its header), until its
  /// turn is over.
  final _turns = <String?, _Turn>{};

  /// The environment variable read for [host] when it is not given.
  static const edgeUrlVariable = 'FEATUREHUB_EDGE_URL';

  /// The environment variable read for a client-evaluated [apiKey] when none
  /// is given; preferred over [serverApiKeyVariable].
  static const clientApiKeyVariable = 'FEATUREHUB_CLIENT_API_KEY';

  /// The environment variable read for a server-evaluated [apiKey] when none
  /// is given and [clientApiKeyVariable] is not set.
  static const serverApiKeyVariable = 'FEATUREHUB_SERVER_API_KEY';

  /// The environment variable read for [mode] when it is not given:
  /// `active`, `passive` or `streaming`.
  static const connectTypeVariable = 'FEATUREHUB_CONNECT_TYPE';

  /// The environment variable read for [pollInterval] when it is not given
  /// (a duration such as `30s`; `0` polls once). Without
  /// [connectTypeVariable], setting it chooses active polling.
  static const connectIntervalVariable = 'FEATUREHUB_CONNECT_INTERVAL';

  static const _testPollingVariable = 'FEATUREHUB_TEST_POLLING';

  /// The environment variable read for [requestTimeout] when polling.
  static const pollingRequestTimeoutVariable = 'FEATUREHUB_POLLING_REQ_TIMEOUT';

  /// The environment variable read for [connectTimeout] when streaming.
  static const sseConnectTimeoutVariable = 'FEATUREHUB_SSE_CONNECT_TIMEOUT';

  /// The environment variable read for [readTimeout] when streaming.
  static const sseReadTimeoutVariable = 'FEATUREHUB_SSE_READ_TIMEOUT';

  /// The environment variable read for the [reconnectPolicy]'s delay after
  /// a network error or a dropped stream, when no policy is given.
  static const sseInitialRetryDelayVariable =
      'FEATUREHUB_SSE_INITIAL_RETRY_DELAY';

  /// The environment variable read for the [reconnectPolicy]'s longest
  /// wait, when no policy is given.
  static const sseMaxRetryDelayVariable = 'FEATUREHUB_SSE_MAX_RETRY_DELAY';

  /// The environment variable read for the [reconnectPolicy]'s backoff
  /// multiplier (a number, at least 1), when no policy is given.
  static const sseBackoffMultiplierVariable =
      'FEATUREHUB_SSE_BACKOFF_MULTIPLIER';

  /// Creates the provider. Anything not given is read from the environment:
  ///
  /// - [host] from `FEATUREHUB_EDGE_URL`;
  /// - [apiKey] from `FEATUREHUB_CLIENT_API_KEY`, or if that is not set
  ///   `FEATUREHUB_SERVER_API_KEY`;
  /// - [mode] from `FEATUREHUB_CONNECT_TYPE` (`active`, `passive` or
  ///   `streaming`, in any case);
  /// - [pollInterval] from `FEATUREHUB_CONNECT_INTERVAL`, a number and a
  ///   unit (`ms`, `s`, `m` or `h`) such as `30s`, or `0`;
  /// - when polling, [requestTimeout] from `FEATUREHUB_POLLING_REQ_TIMEOUT`;
  /// - when streaming, [connectTimeout] from `FEATUREHUB_SSE_CONNECT_TIMEOUT`
  ///   and [readTimeout] from `FEATUREHUB_SSE_READ_TIMEOUT`;
  /// - without a [reconnectPolicy], [defaultReconnectPolicy] with its delay
  ///   from `FEATUREHUB_SSE_INITIAL_RETRY_DELAY`, its longest wait from
  ///   `FEATUREHUB_SSE_MAX_RETRY_DELAY` and its multiplier from
  ///   `FEATUREHUB_SSE_BACKOFF_MULTIPLIER`.
  ///
  /// A setting given in code always wins over the environment: a [mode]
  /// given means `FEATUREHUB_CONNECT_TYPE` is not read, but the interval still
  /// comes from `FEATUREHUB_CONNECT_INTERVAL` if [pollInterval] is not given.
  /// With a [transportFactory], neither is read.
  ///
  /// Unless a mode is given (in code or the environment), the provider polls
  /// actively if there is a poll interval (and always for a [featuresUrl]),
  /// and otherwise streams, for client- and server-evaluated keys alike. Active
  /// and passive polling require a poll interval: there is no default.
  ///
  /// With a [featuresUrl], the provider polls that server instead of
  /// FeatureHub (the host and API key are then not read from the
  /// environment), and needs a [pollInterval]. With none of these (given or
  /// in the environment), it gets its features from [stores] alone.
  ///
  /// Throws an [ArgumentError] if there is a host but no API key or the
  /// reverse, if a [featuresUrl] is given with them or with streaming, if
  /// there is nothing to get features from, if the poll interval is
  /// invalid or missing for polling, or if an environment variable's value
  /// is not valid. [environment] replaces the
  /// process environment (for tests), and [connectionFactory] the connection
  /// to FeatureHub (for tests).
  factory FeatureHubProvider({
    String? host,
    String? apiKey,
    String? featuresUrl,
    bool sendContext = false,
    Map<String, String> headers = const {},
    Dio? dio,
    http.Client? httpClient,
    FeatureHubTransportFactory? transportFactory,
    FeatureHubUpdateMode? mode,
    Duration? pollInterval,
    Duration waitForReady = const Duration(seconds: 10),
    ReconnectPolicy? reconnectPolicy,
    Duration? connectTimeout,
    Duration? requestTimeout,
    Duration? readTimeout,
    bool catchAndReleaseMode = false,
    List<FeatureStore> stores = const [],
    List<ValueInterceptor> interceptors = const [],
    Map<String, String>? environment,
    FeatureHubConnection Function(FeatureHubProvider provider)?
    connectionFactory,
  }) {
    final env = FeatureHubEnvironment(environment ?? Platform.environment);
    String? setting(String name) => env[name];
    // for test processes only (featurehub-protocol.yaml
    // polling_transport.interval.test_mode); deliberately undocumented
    if (pollingTestModeRequested(setting(_testPollingVariable))) {
      enablePollingTestMode();
    }

    final resolvedUrl = _nonEmpty(featuresUrl);
    if (resolvedUrl != null &&
        (_nonEmpty(host) != null || _nonEmpty(apiKey) != null)) {
      throw ArgumentError(
        'FeatureHubProvider takes a featuresUrl or a host and apiKey, not both',
        'featuresUrl',
      );
    }
    // with a featuresUrl, FeatureHub settings in the environment are ignored
    final resolvedHost = resolvedUrl != null
        ? null
        : _nonEmpty(host) ?? setting(edgeUrlVariable);
    final resolvedKey = resolvedUrl != null
        ? null
        : _nonEmpty(apiKey) ??
              setting(clientApiKeyVariable) ??
              setting(serverApiKeyVariable);
    if (resolvedHost == null && resolvedKey == null) {
      if (resolvedUrl == null && transportFactory == null && stores.isEmpty) {
        throw ArgumentError(
          'FeatureHubProvider requires a host and an apiKey (or '
              '$edgeUrlVariable and $clientApiKeyVariable or '
              '$serverApiKeyVariable to be set), a featuresUrl, a '
              'transportFactory, or stores to get its features from',
          'host',
        );
      }
    } else if (resolvedHost == null) {
      throw ArgumentError(
        'FeatureHubProvider requires a host, or $edgeUrlVariable to be set',
        'host',
      );
    } else if (resolvedKey == null) {
      throw ArgumentError(
        'FeatureHubProvider requires an apiKey, or $clientApiKeyVariable or '
            '$serverApiKeyVariable to be set',
        'apiKey',
      );
    }

    // with a transportFactory, the mode and interval are not read
    final fromEnvironment = transportFactory == null;
    var interval = pollInterval;
    if (interval == null && fromEnvironment) {
      interval = env.duration(connectIntervalVariable);
      if (interval != null &&
          interval != Duration.zero &&
          interval < minPollingInterval) {
        throw ArgumentError(
          '$connectIntervalVariable must be 0 (connect once) or at least 5s, '
          'not "${setting(connectIntervalVariable)}"',
        );
      }
    }
    final environmentMode = mode == null && fromEnvironment
        ? env.mode(connectTypeVariable)
        : null;

    final resolvedMode =
        mode ??
        environmentMode ??
        (interval == null && resolvedUrl == null
            ? FeatureHubUpdateMode.streaming
            : FeatureHubUpdateMode.activePolling);
    if (environmentMode == FeatureHubUpdateMode.streaming &&
        pollInterval == null &&
        setting(connectIntervalVariable) != null) {
      _log.warning(
        'featurehub: $connectIntervalVariable is not used when streaming '
        '($connectTypeVariable=streaming)',
      );
    }
    if (resolvedUrl != null &&
        transportFactory == null &&
        resolvedMode == FeatureHubUpdateMode.streaming) {
      throw ArgumentError(
        'Features from a featuresUrl are polled: use activePolling or '
            'passivePolling',
        'mode',
      );
    }
    if (resolvedMode != FeatureHubUpdateMode.streaming && interval == null) {
      throw ArgumentError(
        '${resolvedMode.name} mode requires a pollInterval, or '
            '$connectIntervalVariable to be set',
        'pollInterval',
      );
    }

    if (resolvedMode != FeatureHubUpdateMode.streaming) {
      // zero polls once; otherwise at least 5 seconds
      validatePollInterval(interval!);
    }

    final streaming = resolvedMode == FeatureHubUpdateMode.streaming;
    final resolvedRequestTimeout =
        requestTimeout ??
        (streaming ? null : env.duration(pollingRequestTimeoutVariable));
    final resolvedConnectTimeout =
        connectTimeout ??
        (streaming ? env.duration(sseConnectTimeoutVariable) : null);
    final resolvedReadTimeout =
        readTimeout ??
        (streaming ? env.duration(sseReadTimeoutVariable) : null);
    final resolvedPolicy = reconnectPolicy ?? _reconnectPolicyFrom(env);

    return FeatureHubProvider._(
      host: resolvedHost,
      apiKey: resolvedKey,
      featuresUrl: resolvedUrl,
      sendContext: sendContext,
      headers: headers,
      dio: dio,
      httpClient: httpClient,
      transportFactory: transportFactory,
      mode: resolvedMode,
      pollInterval: resolvedMode == FeatureHubUpdateMode.streaming
          ? null
          : interval,
      waitForReady: waitForReady,
      reconnectPolicy: resolvedPolicy,
      connectTimeout: resolvedConnectTimeout,
      requestTimeout: resolvedRequestTimeout,
      readTimeout: resolvedReadTimeout,
      catchAndReleaseMode: catchAndReleaseMode,
      stores: stores,
      interceptors: interceptors,
      connectionFactory: connectionFactory,
    );
  }

  /// Creates a read-only provider: its features come from [store], which
  /// processes share (such as `RedisFeatureStore`), and it never connects to
  /// FeatureHub or writes to the store.
  ///
  /// Something else must keep the store up to date: at least one process
  /// with a FeatureHub connection and the same store (not read-only), for the
  /// same environment and with the same prefix. It can use any FeatureHub
  /// SDK.
  ///
  /// [apiKey] must be client-evaluated (contain `*`). It only names the
  /// environment, and is sent nowhere. If it is not given it is read from
  /// `FEATUREHUB_CLIENT_API_KEY`; no other setting is read from the
  /// environment, so `FEATUREHUB_EDGE_URL` makes no difference.
  ///
  /// The store is read at the start and then at its refresh interval, 5
  /// seconds in this mode unless it is configured with another. If there are
  /// no features within [waitForReady], initialization fails, but the store
  /// is still read: the provider becomes ready (`PROVIDER_READY`) when they
  /// appear. Once ready it keeps the features it has if the store fails or
  /// loses them.
  ///
  /// [stores] are others to use with it, such as a local YAML file. They are
  /// attached first, and features from [store] replace theirs.
  ///
  /// Throws an [ArgumentError] without an API key, or with a server-evaluated
  /// one. [environment] replaces the process environment (for tests).
  factory FeatureHubProvider.readOnly({
    String? apiKey,
    required SharedFeatureStore store,
    List<FeatureStore> stores = const [],
    List<ValueInterceptor> interceptors = const [],
    Duration waitForReady = const Duration(seconds: 10),
    Map<String, String>? environment,
  }) {
    final env = FeatureHubEnvironment(environment ?? Platform.environment);
    final key = _nonEmpty(apiKey) ?? env[clientApiKeyVariable];
    if (key == null) {
      throw ArgumentError(
        'A read-only FeatureHubProvider requires an apiKey, or '
            '$clientApiKeyVariable to be set: it names the environment',
        'apiKey',
      );
    }
    if (!isClientEvaluatedKeys([key])) {
      throw ArgumentError(
        'A read-only FeatureHubProvider requires a client-evaluated apiKey '
            '(one containing *): features evaluated for one context cannot be '
            'shared',
        'apiKey',
      );
    }
    final environmentId = environmentIdFromApiKey(key);
    if (environmentId.isEmpty ||
        environmentId == environmentIdFromApiKey(null)) {
      throw ArgumentError(
        'A read-only FeatureHubProvider requires an apiKey that names its '
            'environment (portfolio/environment/key, or environment/key)',
        'apiKey',
      );
    }
    return FeatureHubProvider._(
      host: null,
      apiKey: key,
      featuresUrl: null,
      sendContext: false,
      headers: const {},
      dio: null,
      httpClient: null,
      transportFactory: null,
      // unused, as there is no connection
      mode: FeatureHubUpdateMode.streaming,
      pollInterval: null,
      waitForReady: waitForReady,
      reconnectPolicy: defaultReconnectPolicy,
      connectTimeout: null,
      requestTimeout: null,
      readTimeout: null,
      catchAndReleaseMode: false,
      stores: [...stores, store],
      interceptors: interceptors,
      connectionFactory: null,
      readOnly: true,
    );
  }

  FeatureHubProvider._({
    required this.host,
    required this.apiKey,
    required this.featuresUrl,
    required this.sendContext,
    required this.headers,
    required this.dio,
    required this.httpClient,
    required this.transportFactory,
    required this.mode,
    required this.pollInterval,
    required this.waitForReady,
    required this.reconnectPolicy,
    required this.connectTimeout,
    required this.requestTimeout,
    required this.readTimeout,
    required this._catchAndReleaseMode,
    required this.stores,
    required this.interceptors,
    required this._connectionFactory,
    this.readOnly = false,
  }) : clientEvaluated = apiKey != null
           ? isClientEvaluatedKeys([apiKey])
           : featuresUrl != null || transportFactory != null
           ? !sendContext
           : true;

  /// True if the provider connects to FeatureHub (it has a [host] and an
  /// [apiKey]).
  bool get connectsToFeatureHub => host != null;

  /// [defaultReconnectPolicy], with the delays and multiplier the
  /// environment sets.
  static ReconnectPolicy _reconnectPolicyFrom(FeatureHubEnvironment env) {
    final delay = env.duration(sseInitialRetryDelayVariable);
    final maxDelay = env.duration(sseMaxRetryDelayVariable);
    final multiplier = env.number(sseBackoffMultiplierVariable, minimum: 1);
    if (delay == null && maxDelay == null && multiplier == null) {
      return defaultReconnectPolicy;
    }
    const d = defaultReconnectPolicy;
    return ReconnectPolicy(
      delay: delay ?? d.delay,
      serverErrorDelay: d.serverErrorDelay,
      maxAttempts: d.maxAttempts,
      backoffMultiplier: multiplier ?? d.backoffMultiplier,
      maxDelay: maxDelay ?? d.maxDelay,
      honourServerRetry: d.honourServerRetry,
      shouldRetryStatus: d.shouldRetryStatus,
    );
  }

  static String? _nonEmpty(String? value) =>
      value == null || value.trim().isEmpty ? null : value.trim();

  @override
  ProviderMetadata get metadata => const ProviderMetadata(name: 'featurehub');

  @override
  Stream<ProviderLifecycleEvent> get providerEvents => _events.stream;

  /// The repository features are resolved from, once initialized.
  ClientFeatureRepository? get repository =>
      _connection?.repository ?? _rejectedRepository;

  bool _catchAndReleaseMode;

  /// Catch and release mode: feature updates are held back until [release]
  /// is called (see [ClientFeatureRepository.catchAndReleaseMode]). It takes
  /// effect once the initial features have arrived, so it can be switched on
  /// when the provider is created. Changes are announced as configuration
  /// changed events when they are released.
  bool get catchAndReleaseMode =>
      repository?.catchAndReleaseMode ?? _catchAndReleaseMode;

  set catchAndReleaseMode(bool value) {
    _catchAndReleaseMode = value;
    repository?.catchAndReleaseMode = value;
  }

  /// In catch and release mode, applies the feature updates held back so
  /// far. Does nothing before initialization.
  Future<void> release() => repository?.release() ?? Future.value();

  void _emit(
    ProviderLifecycleEventType type,
    String message, {
    ErrorCode? errorCode,
    List<String>? flagsChanged,
  }) {
    if (_events.isClosed) return;
    _events.add(
      ProviderLifecycleEvent(
        type,
        message,
        errorCode: errorCode,
        flagsChanged: flagsChanged,
      ),
    );
  }

  Future<void>? _initializing;

  /// The user a provider with a server-evaluated key is for, once a context or
  /// a resolution has said: also of the next connection, if one that failed is
  /// initialized again.
  final _user = ClientContext()..restrictToOneUser();

  /// Whether there has been a connection: a resolution before that does not say
  /// who the user is.
  bool _connected = false;

  /// A connection the application gave, which has not been used yet, as the
  /// context was another user's.
  FeatureHubConnection? _given;

  /// The connection in use: the one that has replaced this provider's, if the
  /// application has made another for its [repository].
  FeatureHubConnection? _current() {
    final connection = _connection;
    if (connection == null) return null;
    return _connection =
        FeatureHubConnection.openFor(connection.repository) ?? connection;
  }

  /// Throws an [AnotherUserException] if [userkey] is not the user's this
  /// provider is for (any is, with features evaluated locally).
  void _checkUser(String? userkey, {bool userKnown = true}) {
    if (clientEvaluated) return;
    if (apiKey != null) _user.checkUser(userkey, userKnown: userKnown);
    repository?.clientContext.checkUser(userkey, userKnown: userKnown);
  }

  /// Connects, and waits for features. Called again while that is in
  /// progress, it waits for the same connection rather than open another, and
  /// once the provider is running it goes on with the one it has.
  ///
  /// With a server-evaluated key, a [context] with another user's
  /// `targetingKey` is refused.
  @override
  Future<void> initializeProvider(
    EvaluationContext context, {
    String? domain,
  }) async {
    if (_shutDown) _failShutDown();
    return _initializing ??= _initialize(
      context,
    ).whenComplete(() => _initializing = null);
  }

  Future<void> _initialize(EvaluationContext context) async {
    if (_current() case final running? when _ready) {
      return _initializeRunning(running, context);
    }

    // check the context first, so nothing is started for an invalid one
    MappedContext? initialContext;
    if (!clientEvaluated) {
      try {
        initialContext = mapEvaluationContext(context.toProviderContext());
        // a connection the application gave may be for a user already
        final given = _given ??= _connectionFactory?.call(this);
        final known = given?.repository.clientContext;
        if (known != null && apiKey != null) _user.sameUserAs(known);
        // (often there is only a global context yet: the first resolution's
        // then says who the user is)
        final userkey = initialContext.userkey;
        final nobody = userkey == null || userkey.isEmpty;
        final nothing = initialContext.attributes.isEmpty;
        if (known != null &&
            known.userKnown &&
            nobody &&
            (nothing || !known.anonymous)) {
          // the context already built is the user's, not this one (but an
          // anonymous user has no key, so any attributes are their new ones)
          initialContext = null;
        } else {
          known?.checkUser(userkey, userKnown: false);
          if (apiKey != null) _user.checkUser(userkey, userKnown: false);
        }
      } on InvalidContextException catch (e) {
        _emit(
          ProviderLifecycleEventType.PROVIDER_ERROR,
          e.message,
          errorCode: ErrorCode.INVALID_CONTEXT,
        );
        throw ProviderException(e.message, code: ErrorCode.INVALID_CONTEXT);
      }
    }

    _forgetRejected();
    // a read-only provider that was not ready in time is still attached
    final retained = readOnly ? _connection : null;
    // any other is replaced, along with what its stores follow
    if (_connection case final earlier? when !readOnly) await _abandon(earlier);
    final given = _given;
    _given = null;
    final connection =
        retained ??
        given ??
        _connectionFactory?.call(this) ??
        FeatureHubConnection(
          host: host,
          apiKey: apiKey,
          featuresUrl: featuresUrl,
          sendContext: sendContext,
          headers: headers,
          dio: dio,
          httpClient: httpClient,
          transportFactory: transportFactory,
          mode: mode,
          // only used when polling, which always has an interval
          pollInterval: pollInterval ?? Duration.zero,
          reconnectPolicy: reconnectPolicy,
          connectTimeout: connectTimeout,
          requestTimeout: requestTimeout,
          readTimeout: readTimeout,
        );
    if (retained == null) {
      _connection = connection;
      _connected = true;
      connection.repository.catchAndReleaseMode = _catchAndReleaseMode;
      if (!clientEvaluated) _followContext(connection.repository);
      for (final interceptor in interceptors) {
        connection.repository.addValueInterceptor(interceptor);
      }
      await _attachStores(
        connection,
        initialContext != null
            ? initialContext.header
            : connection.repository.clientContext.generateHeader(),
      );
    }

    var readiness = Readyness.NotReady;
    if (!_shutDown) {
      try {
        final started = connection.startAndWait(
          waitForReady,
          context: initialContext,
          userKnown: false,
        );
        _awaiting = true;
        readiness = await started;
      } catch (e, s) {
        // a transport of the application's own (the built-in ones retry)
        if (!_shutDown) {
          _log.warning(
            '${connection.sourceDescription} did not start',
            safeError(e),
            s,
          );
          final message =
              '${connection.sourceDescription} did not start: ${safeError(e)}';
          _emit(
            ProviderLifecycleEventType.PROVIDER_ERROR,
            message,
            errorCode: ErrorCode.GENERAL,
          );
          await _abandon(connection);
          throw ProviderException(message, code: ErrorCode.GENERAL);
        }
      }
    }
    if (_shutDown) {
      // shut down meanwhile: what was attached or started since is closed
      await _abandon(connection);
      _failShutDown();
    }

    // Stale with the source stopped for good: it stopped with the first
    // features (READY, then STALE). Stale only because a context change is in
    // progress is not ready: a timeout (providers.initialisation)
    final stopped = connection.connectionFailed || connection.environmentStale;
    if (readiness != Readyness.Ready &&
        !(readiness == Readyness.Stale && stopped)) {
      final fatal = readiness == Readyness.Failed;
      final message = fatal
          ? _rejected(connection)
          : connection.onlyRequestFailed
          ? '${connection.sourceDescription} did not give its features, and is not asked again: the poll interval is 0.'
          : '${connection.sourceDescription} did not become ready within '
                '$waitForReady.';
      _emit(
        ProviderLifecycleEventType.PROVIDER_ERROR,
        message,
        errorCode: fatal ? ErrorCode.PROVIDER_FATAL : ErrorCode.GENERAL,
      );
      if (fatal) {
        await _reject(connection);
      } else {
        // the features may still arrive
        await _lateReady?.cancel();
        if (!_shutDown) {
          _awaitFeatures(connection);
        }
      }
      throw ProviderException(
        message,
        code: fatal ? ErrorCode.PROVIDER_FATAL : ErrorCode.GENERAL,
      );
    }

    _becomeReady(connection);
  }

  /// Initialized again while it is running, for a second OpenFeature domain
  /// say: nothing is requested, and it goes on as it was. (A change of the
  /// user's own context comes with their next resolution.)
  void _initializeRunning(
    FeatureHubConnection connection,
    EvaluationContext context,
  ) {
    if (!clientEvaluated) {
      try {
        final mapped = mapEvaluationContext(context.toProviderContext());
        final userkey = mapped.userkey;
        if (userkey != null && userkey.isNotEmpty) _checkUser(userkey);
      } on InvalidContextException catch (e) {
        // (no event: it is as ready as it was)
        throw ProviderException(e.message, code: ErrorCode.INVALID_CONTEXT);
      }
    }
    // (it only asks if its one request failed, and nothing else would)
    connection.start().ignore();
    _becomeReady(connection);
  }

  Never _failShutDown() {
    const message =
        'This FeatureHub provider has been shut down, and its stores and '
        'interceptors closed: create a new one.';
    _emit(
      ProviderLifecycleEventType.PROVIDER_ERROR,
      message,
      errorCode: ErrorCode.PROVIDER_FATAL,
    );
    throw ProviderException(message, code: ErrorCode.PROVIDER_FATAL);
  }

  /// Attaches the stores, before the connection starts, so that the
  /// features they hold are available straight away.
  Future<void> _attachStores(
    FeatureHubConnection connection,
    String? contextHeader,
  ) async {
    for (final store in stores) {
      if (_shutDown) break;
      // (closed with the provider, also while it is still attaching)
      _attached.add(store);
      try {
        await store.attach(
          FeatureStoreTarget(
            repository: connection.repository,
            host: host,
            apiKey: apiKey,
            featuresUrl: featuresUrl,
            sendsContext: !clientEvaluated,
            contextHeader: contextHeader,
            readOnly: readOnly,
          ),
        );
        // shut down meanwhile: it is closed again
        if (_shutDown) _attached.add(store);
      } catch (e, s) {
        _attached.remove(store);
        _log.warning('A FeatureHub store failed to attach', safeError(e), s);
      }
    }
  }

  /// The features may still arrive: the provider is ready once they do.
  void _awaitFeatures(FeatureHubConnection connection) {
    _awaiting = true;
    _lateReady = connection.repository.readynessStream
        .where(
          (r) =>
              r == Readyness.Ready ||
              r == Readyness.Failed ||
              // (it stopped with its first features)
              r == Readyness.Stale &&
                  (connection.connectionFailed || connection.environmentStale),
        )
        .take(1)
        .listen(
          (r) => r == Readyness.Failed
              ? _rejectedLate(connection)
              : _becomeReady(connection),
        );
  }

  /// The repository of the connection that was rejected before any features,
  /// for which the application may make another.
  ClientFeatureRepository? _rejectedRepository;
  StreamSubscription<bool>? _replaced;

  /// The connection was rejected before any features, which is fatal: closes
  /// it, and what was opened with it. If the application makes another in its
  /// place, the provider goes on with that one. It is then only in error,
  /// as OpenFeature gives a fatal provider no resolutions, and with passive
  /// polling only those ask FeatureHub again.
  Future<void> _reject(FeatureHubConnection connection) async {
    await _abandon(connection);
    if (_shutDown) return;
    final repository = _rejectedRepository = connection.repository;
    _replaced = repository.connectionFailedStream
        .where((failed) => !failed)
        .take(1)
        .listen((_) async {
          final other = FeatureHubConnection.openFor(repository);
          if (other == null) return;
          _forgetRejected();
          _connection = other;
          _emit(
            ProviderLifecycleEventType.PROVIDER_ERROR,
            '${other.sourceDescription} has not given its features yet: another '
            'connection has replaced the one that was rejected.',
            errorCode: ErrorCode.GENERAL,
          );
          await _attachStores(other, repository.clientContext.generateHeader());
          if (!_shutDown && identical(_connection, other)) {
            _awaitFeatures(other);
          }
        });
  }

  void _forgetRejected() {
    _replaced?.cancel();
    _replaced = null;
    _rejectedRepository = null;
  }

  /// The source rejected the provider after initialization had timed out.
  Future<void> _rejectedLate(FeatureHubConnection connection) async {
    if (_shutDown) return;
    _emit(
      ProviderLifecycleEventType.PROVIDER_ERROR,
      _rejected(connection),
      errorCode: ErrorCode.PROVIDER_FATAL,
    );
    await _reject(connection);
  }

  /// Closes what an initialization that failed has opened.
  Future<void> _abandon(FeatureHubConnection connection) async {
    _forgetRejected();
    _connection = null;
    _ready = _awaiting = _changedBeforeReady = false;
    _lateReady?.cancel();
    _lateReady = null;
    _tracker?.cancel();
    _tracker = null;
    try {
      await connection.close();
    } catch (e, s) {
      _log.warning(
        '${connection.sourceDescription} failed to close',
        safeError(e),
        s,
      );
    }
    await _closeStores();
  }

  void _becomeReady(FeatureHubConnection connection) {
    if (_shutDown) return;
    _lateReady?.cancel();
    _lateReady = null;
    _tracker?.cancel();
    _ready = true;
    _emit(ProviderLifecycleEventType.PROVIDER_READY, 'FeatureHub is ready');

    _tracker = ProviderStateTracker(
      connection.repository,
      // a permanent stop after features: keep resolving from the last ones
      onStale: (cause) =>
          _emit(ProviderLifecycleEventType.PROVIDER_STALE, switch (cause) {
            StaleCause.environmentStale =>
              'The FeatureHub environment is stale: features will not be '
                  'updated again',
            StaleCause.connectionFailed =>
              '${_rejected(connection)} Features will not be updated again.',
          }),
      onFlagsChanged: (keys) => _emit(
        ProviderLifecycleEventType.PROVIDER_CONFIGURATION_CHANGED,
        'FeatureHub features changed',
        flagsChanged: keys,
      ),
      onReady: () => _emit(
        ProviderLifecycleEventType.PROVIDER_READY,
        'FeatureHub is ready again, with another connection',
      ),
    );
  }

  static String _rejected(FeatureHubConnection connection) =>
      connection.connectsToFeatureHub
      ? 'FeatureHub rejected the API key, or the environment does not exist.'
      : '${connection.sourceDescription} rejected the request.';

  /// The stores that attached to this provider: one that refused may be
  /// another provider's, which goes on using it.
  final _attached = <FeatureStore>[];

  Future<void> _closeStores() async {
    // (each taken as it is closed, as one may close the provider again)
    while (_attached.isNotEmpty) {
      final store = _attached.first;
      _attached.remove(store);
      try {
        await store.close();
      } catch (e, s) {
        _log.warning('A FeatureHub store failed to close', safeError(e), s);
      }
    }
  }

  @override
  Future<void> shutdownProvider() async {
    _shutDown = true;
    _ready = false;
    _forgetRejected();
    await _lateReady?.cancel();
    _lateReady = null;
    await _tracker?.cancel();
    _tracker = null;
    final connection = _current();
    _connection = null;
    final given = _given;
    _given = null;
    final closesInterceptors = !_interceptorsClosed;
    _interceptorsClosed = true;
    // (everything is closed, though one of them fails, and only once, though
    // one of them closes this again)
    for (final opened in [connection, given]) {
      try {
        await opened?.close();
      } catch (e, s) {
        _log.warning(
          '${opened!.sourceDescription} failed to close',
          safeError(e),
          s,
        );
      }
    }
    await _closeStores();
    if (!closesInterceptors) return;
    for (final interceptor in interceptors) {
      try {
        interceptor.close();
      } catch (e, s) {
        _log.warning('A value interceptor failed to close', safeError(e), s);
      }
    }
  }

  bool _interceptorsClosed = false;

  @override
  Future<FlagEvaluationResult<bool>> getBooleanFlag(
    String flagKey,
    bool defaultValue, {
    Map<String, dynamic>? context,
  }) => _resolve(flagKey, FeatureKind.boolean, defaultValue, context);

  @override
  Future<FlagEvaluationResult<String>> getStringFlag(
    String flagKey,
    String defaultValue, {
    Map<String, dynamic>? context,
  }) => _resolve(flagKey, FeatureKind.string, defaultValue, context);

  @override
  Future<FlagEvaluationResult<int>> getIntegerFlag(
    String flagKey,
    int defaultValue, {
    Map<String, dynamic>? context,
  }) => _resolve(flagKey, FeatureKind.integer, defaultValue, context);

  @override
  Future<FlagEvaluationResult<double>> getDoubleFlag(
    String flagKey,
    double defaultValue, {
    Map<String, dynamic>? context,
  }) => _resolve(flagKey, FeatureKind.double, defaultValue, context);

  @override
  Future<FlagEvaluationResult<Map<String, dynamic>>> getObjectFlag(
    String flagKey,
    Map<String, dynamic> defaultValue, {
    Map<String, dynamic>? context,
  }) => _resolve(flagKey, FeatureKind.object, defaultValue, context);

  Future<FlagEvaluationResult<T>> _resolve<T>(
    String flagKey,
    FeatureKind kind,
    T defaultValue,
    Map<String, dynamic>? context,
  ) async {
    final connection = _current();
    final FeatureHubResolution<T> resolution;

    if (connection == null ||
        !_ready && !_asksBeforeReady(connection, context)) {
      // passive polling: nothing else asks again for features that did not
      // arrive in time
      if (connection != null && _lateReady != null) {
        _refreshIfStale(connection).ignore();
      }
      if (connection?.repository.readyness == Readyness.Failed) {
        resolution = fatalResolution(defaultValue);
      } else {
        // even with no features yet, it says who the user is
        if (_connected && !clientEvaluated) {
          try {
            _checkUser(mapEvaluationContext(context).userkey);
          } on InvalidContextException catch (e) {
            return _result(flagKey, invalidContextResolution(defaultValue, e));
          }
        }
        resolution = notReadyResolution(defaultValue);
      }
    } else {
      try {
        final mapped = mapEvaluationContext(context);
        _checkUser(mapped.userkey);
        // (another context is asked for itself, below)
        if (connection.isCurrentContext(mapped)) {
          final ownChanges = _ownChanges;
          final refreshed = _refreshIfStale(connection);
          // (while its first features are awaited, there is one wait, below)
          if (clientEvaluated ||
              !_turns.containsKey(mapped.header) &&
                  !connection.contextChangePending &&
                  connection.repository.readyness != Readyness.NotReady) {
            await refreshed;
            if (!clientEvaluated &&
                ownChanges != _ownChanges &&
                !_evaluatesFor(connection, mapped)) {
              return _result(flagKey, contextPendingResolution(defaultValue));
            }
          }
        }
        final evaluation = clientEvaluated
            ? connection.repository.evaluate(
                flagKey,
                context: mapped.strategyContext,
              )
            : await _serverEvaluated(connection, flagKey, mapped);
        resolution = switch (evaluation) {
          EvaluatedFeature() => resolveFromEvaluation(
            flagKey,
            kind,
            defaultValue,
            evaluation,
          ),
          _ContextNotReady.pending => contextPendingResolution(defaultValue),
          _ContextNotReady.unavailable => contextUnavailableResolution(
            defaultValue,
          ),
          _ContextNotReady.none => notReadyResolution(defaultValue),
          _ContextNotReady.rejected => fatalResolution(defaultValue),
          _ => throw StateError('unexpected $evaluation'),
        };
      } on InvalidContextException catch (e) {
        return _result(flagKey, invalidContextResolution(defaultValue, e));
      } catch (e, s) {
        _log.warning(
          "FeatureHub evaluation of '$flagKey' failed",
          safeError(e),
          s,
        );
        return _result(flagKey, generalErrorResolution(defaultValue, e));
      }
    }

    return _result(flagKey, resolution);
  }

  /// Whether a resolution with [context] waits for its features though there
  /// have been none yet: with a server-evaluated key, one whose context is not
  /// the one being waited for asks for its own, and those after it wait too.
  bool _asksBeforeReady(
    FeatureHubConnection connection,
    Map<String, dynamic>? context,
  ) {
    if (clientEvaluated || !_awaiting) return false;
    if (connection.repository.readyness == Readyness.Failed) return false;
    try {
      final mapped = mapEvaluationContext(context);
      _checkUser(mapped.userkey);
      return _changedBeforeReady |= !connection.isCurrentContext(mapped);
    } on InvalidContextException {
      return false;
    }
  }

  /// Whether the connection has been started, or replaced one that had been,
  /// and its first features may come.
  bool _awaiting = false;

  /// Whether a resolution has asked for another context than initialization's
  /// before any features have come.
  bool _changedBeforeReady = false;

  /// Passive polling: refreshes features that are out of date, waiting for at
  /// most [waitForReady] from when the refresh started. The features held are
  /// then used, and the request carries on.
  Future<void> _refreshIfStale(FeatureHubConnection connection) {
    final refresh = _refresh ??= Future.sync(connection.refreshIfStale)
        .catchError((Object e, StackTrace s) {
          // a transport of the application's own (the built-in ones log it)
          _log.warning(
            '${connection.sourceDescription} did not refresh',
            safeError(e),
            s,
          );
        })
        .whenComplete(() {
          _refresh = null;
          _refreshing
            ..stop()
            ..reset();
        });
    if (!_refreshing.isRunning) _refreshing.start();
    final left = waitForReady - _refreshing.elapsed;
    return left <= Duration.zero
        ? Future.value()
        : refresh.timeout(left, onTimeout: () {});
  }

  /// Server-evaluated keys: switches the provider's one context if needed,
  /// waits for its features and reads the feature, serialised with every
  /// other server-evaluated resolution. A [_ContextNotReady] if the
  /// context's features have not arrived within [waitForReady], or can no
  /// longer be fetched: another context's features are never used.
  ///
  /// Resolutions for the same context, made while it is waited for or its turn
  /// has yet to come, share one request and one wait.
  Future<Object> _serverEvaluated(
    FeatureHubConnection connection,
    String flagKey,
    MappedContext context,
  ) {
    final read = (flagKey: flagKey, result: Completer<Object>());
    if (_turns[context.header] case final turn?) {
      turn.reads.add(read);
    } else {
      final turn = _turns[context.header] = _Turn(context)..reads.add(read);
      _lock = _lock.then((_) => _take(turn, connection));
    }
    return read.result.future;
  }

  /// Fetches the features for a [turn]'s context and makes its reads, all at
  /// once: no other context can be asked for between them. It never throws.
  Future<void> _take(_Turn turn, FeatureHubConnection connection) async {
    if (turn.isOvertaken) return;
    final context = turn.context;
    Object Function(String flagKey) evaluate;
    try {
      // once the source has stopped for good, nothing is fetched: the last
      // features serve only the context they belong to
      _changingTo = (header: context.header);
      final Future<Readyness> arrived;
      try {
        arrived = connection.setContext(context, waitForReady, askAgain: false);
      } finally {
        _changingTo = null;
      }
      await Future.any([arrived, turn.overtaken]);
      evaluate = (flagKey) => _evaluateFor(connection, context, flagKey);
    } catch (e, s) {
      evaluate = (_) => Error.throwWithStackTrace(e, s);
    }
    if (turn.isOvertaken) return;
    // (one made from now on waits again)
    _turns.remove(context.header);
    for (final (:flagKey, :result) in turn.reads) {
      try {
        result.complete(evaluate(flagKey));
      } catch (e, s) {
        result.completeError(e, s);
      }
    }
  }

  /// The context a turn is changing to, while it does.
  ({String? header})? _changingTo;

  /// How many times the application itself has changed the context, other than
  /// with a resolution.
  int _ownChanges = 0;

  /// Has the resolutions for other contexts end at once when the application
  /// changes the context itself, or gives the one it has again: they never
  /// change it back.
  void _followContext(ClientFeatureRepository repository) {
    void given(String? header) {
      if (_changingTo case final turn? when turn.header == header) return;
      _ownChanges++;
      for (final turn in [..._turns.values]) {
        if (turn.context.header == header) continue;
        _turns.remove(turn.context.header);
        turn.overtake();
      }
    }

    // (it is called as it is registered)
    var registered = false;
    repository.clientContext.registerChangeHandler((header) async {
      if (registered) given(header);
    }).ignore();
    registered = true;
    FeatureHubConnection.onContextGivenAgain(repository, given);
  }

  /// The connection that has replaced [asked], or [asked].
  FeatureHubConnection _newest(FeatureHubConnection asked) =>
      FeatureHubConnection.openFor(asked.repository) ?? asked;

  bool _evaluatesFor(FeatureHubConnection asked, MappedContext context) =>
      _newest(asked).isCurrentContext(context);

  Object _evaluateFor(
    FeatureHubConnection asked,
    MappedContext context,
    String flagKey,
  ) {
    final connection = _newest(asked);
    switch (connection.repository.readyness) {
      case Readyness.NotReady:
        return _ContextNotReady.none;
      case Readyness.Failed:
        return _ContextNotReady.rejected;
      case Readyness.Ready || Readyness.Stale:
    }
    if (connection.contextChangePending) return _ContextNotReady.pending;
    // (the application has changed it since, on the connection itself)
    if (!connection.isCurrentContext(context)) return _ContextNotReady.pending;
    if (connection.contextUnavailable) return _ContextNotReady.unavailable;
    return connection.repository.evaluate(flagKey);
  }

  FlagEvaluationResult<T> _result<T>(
    String flagKey,
    FeatureHubResolution<T> resolution,
  ) => FlagEvaluationResult<T>(
    flagKey: flagKey,
    value: resolution.value,
    reason: resolution.reason,
    variant: resolution.variant,
    errorCode: _errorCode(resolution.errorCode),
    errorMessage: resolution.errorMessage,
    flagMetadata: resolution.flagMetadata,
    evaluatedAt: DateTime.now(),
    evaluatorId: metadata.name,
  );

  static ErrorCode? _errorCode(ResolutionErrorCode? code) => switch (code) {
    null => null,
    ResolutionErrorCode.providerNotReady => ErrorCode.PROVIDER_NOT_READY,
    ResolutionErrorCode.providerFatal => ErrorCode.PROVIDER_FATAL,
    ResolutionErrorCode.flagNotFound => ErrorCode.FLAG_NOT_FOUND,
    ResolutionErrorCode.typeMismatch => ErrorCode.TYPE_MISMATCH,
    ResolutionErrorCode.parseError => ErrorCode.PARSE_ERROR,
    ResolutionErrorCode.invalidContext => ErrorCode.INVALID_CONTEXT,
    ResolutionErrorCode.general => ErrorCode.GENERAL,
  };
}

/// A resolution waiting for its context's features.
typedef _Read = ({String flagKey, Completer<Object> result});

/// The resolutions that share one wait for a context's features.
class _Turn {
  final MappedContext context;
  final reads = <_Read>[];
  final _overtaken = Completer<void>();

  _Turn(this.context);

  /// Completes if the application changes the context itself before these have
  /// been made.
  Future<void> get overtaken => _overtaken.future;
  bool get isOvertaken => _overtaken.isCompleted;

  void overtake() {
    _overtaken.complete();
    for (final read in reads) {
      read.result.complete(_ContextNotReady.pending);
    }
  }
}

/// Why a server-evaluated resolution has no features for its context.
enum _ContextNotReady {
  /// They have not arrived within the wait.
  pending,

  /// The source stopped for good with another context's features.
  unavailable,

  /// There have been none at all yet.
  none,

  /// The source rejected the request before there were any.
  rejected,
}
