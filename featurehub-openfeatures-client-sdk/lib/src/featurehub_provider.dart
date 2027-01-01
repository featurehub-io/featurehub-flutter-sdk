import 'dart:async';

import 'package:dio/dio.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart'
    as fh;
import 'package:featurehub_sse_client/featurehub_sse_client.dart'
    show ReconnectPolicy;
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';

final _log = Logger('featurehub_openfeature_client');

/// The FeatureHub provider for the OpenFeature Dart client SDK, for Flutter
/// (Android, iOS) and browser applications.
///
/// The provider keeps the whole feature bundle of one FeatureHub environment
/// in a local repository, kept up to date by passive polling (the default:
/// a resolution refreshes features older than [pollInterval]), active polling,
/// or streaming (native `EventSource` in browsers, `featurehub_sse_client`
/// elsewhere), and resolves every flag synchronously from it.
///
/// - **Server-evaluated API keys** (recommended for applications, since a
///   client-evaluated key exposes every rollout strategy to the device):
///   FeatureHub Edge evaluates the bundle for the application's evaluation
///   context: one user, one provider and one context. Never use a provider
///   for more than one user: create a new one for another. Another user's
///   context (another `targetingKey`, or going to or from none) is refused
///   with `invalidContext`. When that user's
///   own attributes change the provider reports `reconciling` and fetches the
///   bundle for the new context; await the context change before resolving
///   flags for it. Resolutions cannot wait (they are synchronous): until the
///   new bundle arrives they return the user's previous values with the
///   reason `STALE`, and once [waitForReady] has passed without it, the
///   default value with `PROVIDER_NOT_READY`.
/// - **Client-evaluated API keys** (containing `*`): every feature's rollout
///   strategies are delivered and evaluated locally, so a context change
///   needs no network request.
///
/// With a [featuresUrl] instead of a [host] and [apiKey], the provider never
/// connects to FeatureHub: it polls (or passively refreshes) the features from
/// your own server's API (see [fh.FeatureSnapshotClient]). With [sendContext]
/// (the default) the server evaluates them for the application's context, so
/// neither a FeatureHub key nor the rollout strategies reach the device, and a
/// context change reconciles as for a server-evaluated key. With none of
/// these the features come from the [stores] alone.
///
/// The OpenFeature `targetingKey` is FeatureHub's `userkey`; see
/// [fh.mapEvaluationContext] for how other attributes are mapped.
final class FeatureHubProvider
    implements
        FeatureProvider,
        InitializableProvider,
        ShutdownProvider,
        ContextReconciliationProvider,
        ProviderEventSource {
  /// The FeatureHub Edge URL, e.g. `https://edge.example.com`, or null if
  /// the provider does not connect to FeatureHub.
  final String? host;

  /// The environment's SDK API key, or null if the provider does not connect
  /// to FeatureHub.
  final String? apiKey;

  /// Your own server's features API, polled instead of FeatureHub (see
  /// [fh.FeatureSnapshotClient]), or null.
  final String? featuresUrl;

  /// With a [featuresUrl] or a [transportFactory] (and no API key): true to
  /// send the evaluation context, so the source evaluates the features for
  /// it; false to evaluate their rollout strategies locally.
  final bool sendContext;

  /// Headers sent with every request, for example for a proxy, gateway or
  /// authentication: to FeatureHub (polling, and streaming except in
  /// browsers, whose `EventSource` cannot send headers) and to
  /// [featuresUrl]. A [transportFactory]'s transport is given them too.
  final Map<String, String> headers;

  /// Makes the polling requests (to FeatureHub or [featuresUrl]), for example
  /// configured with a proxy. By default one is created.
  final Dio? dio;

  /// Makes the streaming connections on Android and iOS (`dart:io`), for
  /// example configured with a proxy. By default one is created. Browsers
  /// use their own `EventSource`.
  ///
  /// One that adds headers itself must not add `x-featurehub` or
  /// `Last-Event-ID`: they are the SDK's own, and it cannot remove them.
  final http.Client? httpClient;

  /// Creates your own transport, replacing the built-in ones: over
  /// WebSockets, another SSE client, or anything else (see
  /// [fh.FeatureHubTransport] for what it has to do).
  final fh.FeatureHubTransportFactory? transportFactory;

  /// [fh.FeatureHubUpdateMode.passivePolling] (a resolution refreshes
  /// features older than [pollInterval]) unless another is given, for any key
  /// and for a [featuresUrl] alike.
  final fh.FeatureHubUpdateMode mode;

  /// For [fh.FeatureHubUpdateMode.activePolling], how often to poll; for
  /// [fh.FeatureHubUpdateMode.passivePolling], how old the features may get before a
  /// resolution refreshes them (in the background).
  final Duration pollInterval;

  /// How long initialization and a context change wait for features. During
  /// a context change, resolutions return the user's previous values (as
  /// `STALE`) for this long, then defaults until the new features arrive.
  final Duration waitForReady;

  /// How streaming reconnects: by default [fh.defaultReconnectPolicy] (3s
  /// after a network error, 30s after a 5xx, doubling each consecutive
  /// failure up to 5 minutes; a 4xx stops). Every value is configurable. In
  /// browsers the native `EventSource` reconnects after a dropped
  /// connection, but a connection error is final: before any features the
  /// provider fails to initialize, after them it goes stale.
  final ReconnectPolicy reconnectPolicy;

  /// How long establishing an HTTP connection may take (null: indefinitely).
  /// In browsers this applies only to polling, since the browser controls
  /// `EventSource` connections.
  final Duration? connectTimeout;

  /// How long a polling request may take, or how long a streaming connection
  /// attempt waits for the stream to open (null: indefinitely). A streaming
  /// attempt that times out is retried according to [reconnectPolicy].
  final Duration? requestTimeout;

  /// How long an open streaming connection may go without data before it is
  /// dropped and reconnected (null: indefinitely; `dart:io` only, browsers
  /// time out connections themselves). FeatureHub may send nothing for up to
  /// 5 minutes, so it should be longer.
  final Duration? readTimeout;

  /// True if features are evaluated locally for each context: [apiKey] is
  /// client-evaluated, a [featuresUrl] or [transportFactory] is used without
  /// [sendContext], or the features come from the stores alone.
  final bool clientEvaluated;

  /// Stores that keep a copy of the features (see [fh.FeatureStore]),
  /// attached before connecting to FeatureHub, so the features they hold are
  /// available straight away.
  final List<fh.FeatureStore> stores;

  /// Interceptors that supply feature values in place of FeatureHub's (see
  /// [fh.ValueInterceptor]), for example local overrides during development. The first
  /// that matches a feature supplies its value; they also override locked
  /// features. They are closed when the provider shuts down, after which it
  /// cannot be initialized again.
  final List<fh.ValueInterceptor> interceptors;

  /// True once [shutdown] has closed the stores and interceptors: the
  /// provider cannot be initialized again.
  bool _shutDown = false;

  final fh.FeatureHubConnection Function(FeatureHubProvider provider)?
  _connectionFactory;

  // synchronous: OpenFeature completes initialization and reconciliation on
  // the terminal event, which must arrive before those calls return
  final _events = StreamController<ProviderEvent>.broadcast(sync: true);
  fh.FeatureHubConnection? _connection;
  fh.ProviderStateTracker? _tracker;

  /// After initialization has timed out, waits for the features.
  StreamSubscription<fh.Readyness>? _lateReady;
  bool _ready = false;

  /// Give both [host] and [apiKey] to connect to FeatureHub, or a
  /// [featuresUrl] to poll your own server, or a [transportFactory] for your
  /// own transport, or none of these to get the features from [stores] alone.
  /// Throws an [ArgumentError] if only one of [host] and [apiKey] is given
  /// (an empty string counts as not given), if a [featuresUrl] is given with
  /// them, or with streaming and no [transportFactory], or if there is
  /// nothing to get features from. [connectionFactory] replaces the whole
  /// connection (for tests).
  FeatureHubProvider({
    String? host,
    String? apiKey,
    String? featuresUrl,
    this.sendContext = true,
    this.headers = const {},
    this.dio,
    this.httpClient,
    this.transportFactory,
    fh.FeatureHubUpdateMode? mode,
    this.pollInterval = const Duration(seconds: 30),
    this.waitForReady = const Duration(seconds: 10),
    this.reconnectPolicy = fh.defaultReconnectPolicy,
    this.connectTimeout,
    this.requestTimeout,
    this.readTimeout,
    this._catchAndReleaseMode = false,
    this.stores = const [],
    this.interceptors = const [],
    this._connectionFactory,
  }) : host = _nonEmpty(host),
       apiKey = _nonEmpty(apiKey),
       featuresUrl = _nonEmpty(featuresUrl),
       // an app polls passively unless it chooses otherwise
       mode = mode ?? fh.FeatureHubUpdateMode.passivePolling,
       clientEvaluated = _nonEmpty(apiKey) != null
           ? fh.isClientEvaluatedKeys([apiKey!.trim()])
           : _nonEmpty(featuresUrl) != null || transportFactory != null
           ? !sendContext
           : true {
    if ((this.host == null) != (this.apiKey == null)) {
      throw ArgumentError(
        'FeatureHubProvider requires both a host and an apiKey, or neither',
        this.host == null ? 'host' : 'apiKey',
      );
    }
    if (this.featuresUrl != null) {
      if (this.host != null) {
        throw ArgumentError(
          'FeatureHubProvider takes a featuresUrl or a host and apiKey, not '
              'both',
          'featuresUrl',
        );
      }
      if (this.mode == fh.FeatureHubUpdateMode.streaming &&
          transportFactory == null) {
        throw ArgumentError(
          'Features from a featuresUrl are polled: use activePolling or '
              'passivePolling',
          'mode',
        );
      }
    }
    if (this.mode != fh.FeatureHubUpdateMode.streaming) {
      // zero polls once; otherwise at least 5 seconds
      fh.validatePollInterval(pollInterval);
    }
    if (this.host == null &&
        this.featuresUrl == null &&
        transportFactory == null &&
        stores.isEmpty) {
      throw ArgumentError(
        'FeatureHubProvider requires a host and an apiKey, a featuresUrl, a '
            'transportFactory, or stores to get its features from',
        'host',
      );
    }
  }

  static String? _nonEmpty(String? value) =>
      value == null || value.trim().isEmpty ? null : value.trim();

  /// True if the provider connects to FeatureHub (it has a [host] and an
  /// [apiKey]).
  bool get connectsToFeatureHub => host != null;

  @override
  ProviderMetadata get metadata => const ProviderMetadata(name: 'featurehub');

  @override
  Stream<ProviderEvent> get events => _events.stream;

  /// The repository features are resolved from, once initialized.
  fh.ClientFeatureRepository? get repository =>
      _connection?.repository ?? _rejectedRepository;

  bool _catchAndReleaseMode;

  /// Catch and release mode: feature updates are held back until [release]
  /// is called (see [fh.ClientFeatureRepository.catchAndReleaseMode]). It takes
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
    ProviderEventType type, {
    String? message,
    ErrorCode? errorCode,
    List<String> flagsChanged = const [],
  }) {
    if (_events.isClosed) return;
    _events.add(
      ProviderEvent(
        type: type,
        message: message,
        errorCode: errorCode,
        flagsChanged: flagsChanged,
      ),
    );
  }

  static Map<String, Object?> _contextMap(EvaluationContext context) =>
      context.asMap();

  Future<void>? _initializing;

  /// The last context given, if FeatureHub cannot represent it, or it is
  /// another user's: for a provider that sends the context, the error every
  /// resolution gives until a valid one is.
  fh.InvalidContextException? _invalidContext;

  /// The user this provider is for, once a context has been given: with a
  /// provider that sends the context, there is never another.
  final _user = fh.ClientContext()..restrictToOneUser();

  /// A connection the application gave, which has not been used yet, as the
  /// context was another user's.
  fh.FeatureHubConnection? _given;

  /// The connection in use: the one that has replaced this provider's, if the
  /// application has made another for its [repository].
  fh.FeatureHubConnection? _current() {
    final connection = _connection;
    if (connection == null) return null;
    return _connection =
        fh.FeatureHubConnection.openFor(connection.repository) ?? connection;
  }

  /// Throws an [fh.InvalidContextException] if FeatureHub cannot represent
  /// [context], or it is another user's. If it is [starting] the provider, a
  /// connection the application gave may be for a user already.
  fh.MappedContext _mapped(EvaluationContext context, {bool starting = false}) {
    final mapped = fh.mapEvaluationContext(_contextMap(context));
    if (starting) {
      final given = _given ??= _connectionFactory?.call(this);
      if (given != null) _user.sameUserAs(given.repository.clientContext);
    }
    _user.checkUser(mapped.userkey);
    return mapped;
  }

  /// How many invalid contexts have been given: a change (or initialization)
  /// that was in progress when one was does not report its end.
  int _invalidContexts = 0;

  /// Initialization was given an invalid context, so nothing has started: the
  /// next valid one starts it.
  bool _awaitingContext = false;

  /// The source stopped for good while the context was invalid: reported once
  /// a valid one has been given.
  fh.StaleCause? _staleUnreported;

  /// The context last asked for, and how long ago.
  String? _askedFor;
  final _asked = Stopwatch();

  /// How long to wait for the features for the context with [header]: asked
  /// for again, what is left of [waitForReady], so repeating a change does not
  /// put off its timeout. Once that has passed, or the only request has failed
  /// (a poll interval of 0), asking is a new try.
  Duration _waitFor(String? header) {
    final left = waitForReady - _asked.elapsed;
    if (_asked.isRunning &&
        header == _askedFor &&
        left > Duration.zero &&
        _connection?.onlyRequestFailed != true) {
      return left;
    }
    _askedFor = header;
    _asked
      ..reset()
      ..start();
    return waitForReady;
  }

  void _rejectContext(fh.InvalidContextException e) {
    _invalidContext = e;
    _invalidContexts++;
    _tracker?.contextLate = false;
    _emit(
      ProviderEventType.error,
      message: e.message,
      errorCode: ErrorCode.invalidContext,
    );
  }

  /// Reports the end of a context change, unless an invalid context has been
  /// given since there were [invalidContexts].
  void _contextChanged(int invalidContexts) {
    if (invalidContexts != _invalidContexts) return;
    _emit(ProviderEventType.contextChanged);
    final cause = _staleUnreported;
    final connection = _current();
    _staleUnreported = null;
    if (cause != null && connection != null) _reportStale(connection, cause);
  }

  void _reportStale(fh.FeatureHubConnection connection, fh.StaleCause cause) =>
      _emit(ProviderEventType.stale, message: _staleMessage(connection, cause));

  /// The context the connection will start with, until it starts.
  fh.MappedContext? _startContext;

  /// Connects, and waits for features. Called again while that is in
  /// progress, it waits for the same connection rather than open another, and
  /// the last context given is the one used.
  @override
  Future<void> initialize(EvaluationContext context, {String? domain}) async {
    if (_shutDown) {
      _emitShutDown();
      return;
    }
    if (_initializing case final initializing?) {
      if (!clientEvaluated) await onContextChanged(context, context);
      return initializing;
    }
    if (_hasAskedOnce) {
      _emit(ProviderEventType.ready);
      return;
    }
    return _initializing = _initialize(
      context,
    ).whenComplete(() => _initializing = null);
  }

  /// Whether this has the features its only request brought (a client-evaluated
  /// key and a poll interval of 0): initialising it again asks for nothing.
  bool get _hasAskedOnce {
    final connection = _current();
    return clientEvaluated &&
        _ready &&
        mode != fh.FeatureHubUpdateMode.streaming &&
        pollInterval == Duration.zero &&
        connection != null &&
        !connection.customTransport &&
        identical(
          fh.FeatureHubConnection.openFor(connection.repository),
          connection,
        ) &&
        !connection.connectionFailed &&
        !connection.environmentStale &&
        !connection.onlyRequestFailed &&
        connection.repository.sourceAnswered;
  }

  Future<void> _initialize(EvaluationContext context) async {
    // check the context first, so nothing is started for an invalid one
    fh.MappedContext? initialContext;
    if (!clientEvaluated) {
      try {
        initialContext = _mapped(context, starting: true);
      } on fh.InvalidContextException catch (e) {
        _awaitingContext = _connection == null;
        _rejectContext(e);
        return;
      }
    }

    _awaitingContext = false;
    _invalidContext = null;
    _staleUnreported = null;
    _startContext = initialContext;
    _forgetRejected();
    // one still waiting for features, along with what its stores follow
    if (_connection case final earlier?) await _abandon(earlier);
    final given = _given;
    _given = null;
    final connection =
        given ??
        _connectionFactory?.call(this) ??
        fh.FeatureHubConnection(
          host: host,
          apiKey: apiKey,
          featuresUrl: featuresUrl,
          sendContext: sendContext,
          headers: headers,
          dio: dio,
          httpClient: httpClient,
          transportFactory: transportFactory,
          mode: mode,
          pollInterval: pollInterval,
          reconnectPolicy: reconnectPolicy,
          connectTimeout: connectTimeout,
          requestTimeout: requestTimeout,
          readTimeout: readTimeout,
        );
    _connection = connection;
    connection.repository.catchAndReleaseMode = _catchAndReleaseMode;
    for (final interceptor in interceptors) {
      connection.repository.addValueInterceptor(interceptor);
    }
    await _attachStores(connection, initialContext?.header);

    var readiness = fh.Readyness.NotReady;
    // (it may have changed while the stores attached)
    final startContext = _startContext;
    _startContext = null;
    if (!_shutDown) {
      try {
        _asked.stop();
        readiness = await connection.startAndWait(
          _waitFor(startContext?.header),
          context: startContext,
          storedContext: initialContext,
        );
      } catch (e, s) {
        // a transport of the application's own (the built-in ones retry)
        if (!_shutDown) {
          _log.warning(
            '${connection.sourceDescription} did not start',
            fh.safeError(e),
            s,
          );
        }
        if (!clientEvaluated &&
            connection.repository.readyness == fh.Readyness.Ready) {
          // a store has given the context's features: they are used, and it is
          // asked again when the application next gives the context
          readiness = fh.Readyness.Ready;
        } else if (!_shutDown) {
          _emit(
            ProviderEventType.error,
            message:
                '${connection.sourceDescription} did not start: ${fh.safeError(e)}',
            errorCode: ErrorCode.general,
          );
          await _abandon(connection);
          return;
        }
      }
    }
    if (_shutDown) {
      // shut down meanwhile: what was attached or started since is closed
      await _abandon(connection);
      _emitShutDown();
      return;
    }

    // Stale with the source stopped for good: it stopped with the first
    // features (READY, then STALE). Stale only because a context change is in
    // progress is not ready: a timeout (providers.initialisation)
    final stopped = connection.connectionFailed || connection.environmentStale;
    if (readiness != fh.Readyness.Ready &&
        !(readiness == fh.Readyness.Stale && stopped)) {
      final fatal = readiness == fh.Readyness.Failed;
      // (running out of time is not reported for an invalid context)
      if (fatal || _invalidContext == null) {
        _emit(
          ProviderEventType.error,
          message: fatal
              ? _rejected(connection)
              : connection.onlyRequestFailed
              ? '${connection.sourceDescription} did not give its features, and is not asked again: the poll interval is 0.'
              : '${connection.sourceDescription} did not become ready within '
                    '$waitForReady.',
          errorCode: fatal ? ErrorCode.providerFatal : ErrorCode.general,
        );
      }
      if (fatal) {
        await _reject(connection);
      } else if (!_shutDown) {
        // the features may still arrive
        _awaitFeatures(connection);
      }
      return;
    }
    _becomeReady(connection);
  }

  void _becomeReady(fh.FeatureHubConnection connection) {
    if (_shutDown) return;
    _ready = true;
    _tracker = fh.ProviderStateTracker(
      connection.repository,
      // a permanent stop after features: keep resolving from the last ones
      onStale: (cause) => _invalidContext == null
          ? _reportStale(connection, cause)
          : _staleUnreported = cause,
      onFlagsChanged: (keys) =>
          _emit(ProviderEventType.configurationChanged, flagsChanged: keys),
      // another connection has replaced the one that stopped
      onReady: () {
        _staleUnreported = null;
        // (with an invalid context, the next valid one's change says so)
        if (_invalidContext == null) _emit(ProviderEventType.ready);
      },
    );
    // (an invalid context given meanwhile is still the current one)
    if (_invalidContext == null) _emit(ProviderEventType.ready);
  }

  /// Attaches the stores, before the connection starts, so that the
  /// features they hold are available straight away.
  Future<void> _attachStores(
    fh.FeatureHubConnection connection,
    String? contextHeader,
  ) async {
    for (final store in stores) {
      if (_shutDown) break;
      // (closed with the provider, also while it is still attaching)
      _attached.add(store);
      try {
        await store.attach(
          fh.FeatureStoreTarget(
            repository: connection.repository,
            host: host,
            apiKey: apiKey,
            featuresUrl: featuresUrl,
            sendsContext: !clientEvaluated,
            contextHeader: contextHeader,
          ),
        );
        // shut down meanwhile: it is closed again
        if (_shutDown) _attached.add(store);
      } catch (e, s) {
        _attached.remove(store);
        _log.warning('A FeatureHub store failed to attach', fh.safeError(e), s);
      }
    }
  }

  /// The features may still arrive: the provider is ready once they do.
  void _awaitFeatures(fh.FeatureHubConnection connection) {
    _lateReady = connection.repository.readynessStream
        .where(
          (r) =>
              r == fh.Readyness.Ready ||
              r == fh.Readyness.Failed ||
              // (it stopped with its first features)
              r == fh.Readyness.Stale &&
                  (connection.connectionFailed || connection.environmentStale),
        )
        .take(1)
        .listen(
          (r) => r == fh.Readyness.Failed
              ? _rejectedLate(connection)
              : _becomeReady(connection),
        );
  }

  /// The repository of the connection that was rejected before any features,
  /// for which the application may make another.
  fh.ClientFeatureRepository? _rejectedRepository;
  StreamSubscription<bool>? _replaced;

  /// The connection was rejected before any features, which is fatal: closes
  /// it, and what was opened with it. If the application makes another in its
  /// place, the provider goes on with that one. It is then only in error,
  /// as OpenFeature gives a fatal provider no resolutions, and with passive
  /// polling only those ask FeatureHub again.
  Future<void> _reject(fh.FeatureHubConnection connection) async {
    await _abandon(connection);
    if (_shutDown) return;
    final repository = _rejectedRepository = connection.repository;
    _replaced = repository.connectionFailedStream
        .where((failed) => !failed)
        .take(1)
        .listen((_) async {
          final other = fh.FeatureHubConnection.openFor(repository);
          if (other == null) return;
          _forgetRejected();
          _connection = other;
          _emit(
            ProviderEventType.error,
            message:
                '${other.sourceDescription} has not given its features yet: another '
                'connection has replaced the one that was rejected.',
            errorCode: ErrorCode.general,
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
  Future<void> _rejectedLate(fh.FeatureHubConnection connection) async {
    if (_shutDown) return;
    _emit(
      ProviderEventType.error,
      message: _rejected(connection),
      errorCode: ErrorCode.providerFatal,
    );
    await _reject(connection);
  }

  /// Refreshes features that are out of date, without waiting. If a transport
  /// of the application's own fails (the built-in ones log it themselves) the
  /// features held are still used.
  void _refresh(fh.FeatureHubConnection connection) {
    Future.sync(connection.refreshIfStale).catchError((Object e, StackTrace s) {
      _log.warning(
        '${connection.sourceDescription} did not refresh',
        fh.safeError(e),
        s,
      );
    }).ignore();
  }

  void _emitShutDown() => _emit(
    ProviderEventType.error,
    message:
        'This FeatureHub provider has been shut down, and its stores and '
        'interceptors closed: create a new one.',
    errorCode: ErrorCode.providerFatal,
  );

  /// Closes what an initialization that failed has opened.
  Future<void> _abandon(fh.FeatureHubConnection connection) async {
    _forgetRejected();
    _connection = null;
    _ready = false;
    _lateReady?.cancel();
    _lateReady = null;
    _tracker?.cancel();
    _tracker = null;
    try {
      await connection.close();
    } catch (e, s) {
      _log.warning(
        '${connection.sourceDescription} failed to close',
        fh.safeError(e),
        s,
      );
    }
    await _closeStores();
  }

  @override
  Future<void> onContextChanged(
    EvaluationContext previousContext,
    EvaluationContext newContext,
  ) async {
    final connection = _current();
    final started = connection != null || _startContext != null;
    if (_rejectedRepository case final rejected?
        when !clientEvaluated && !started) {
      // nothing is asked for it, unless another connection is made
      try {
        final mapped = _mapped(newContext);
        mapped.applyTo(rejected.clientContext);
        rejected.clientContext.build();
      } on fh.InvalidContextException catch (e) {
        _rejectContext(e);
        return;
      }
      _invalidContext = null;
      _emit(ProviderEventType.contextChanged);
      return;
    }
    if (clientEvaluated || !started && !_awaitingContext) {
      // client-evaluated features are evaluated against each new context
      _emit(ProviderEventType.contextChanged);
      return;
    }

    final fh.MappedContext mapped;
    try {
      mapped = _mapped(newContext, starting: !started);
    } on fh.InvalidContextException catch (e) {
      // no request is made for it, and the connection keeps the last valid one
      _rejectContext(e);
      return;
    }
    _invalidContext = null;
    final invalidContexts = _invalidContexts;

    if (!started) {
      // initialized with an invalid context: this one starts it
      await initialize(newContext);
      if (_ready) _contextChanged(invalidContexts);
      return;
    }

    if (_startContext != null || connection == null) {
      // not started yet: start with this context instead
      _startContext = mapped;
      await _initializing;
      _contextChanged(invalidContexts);
      return;
    }

    if (_tracker?.stale == true) {
      // the source has stopped for good: nothing is fetched, and the last
      // features serve only the context they belong to
      await connection.setContext(mapped, waitForReady);
      _contextChanged(invalidContexts);
      return;
    }

    _emit(ProviderEventType.reconciling);
    _tracker?.contextLate = false;
    // if the source fails for good meanwhile, the provider goes stale and
    // the last features serve only the context they belong to
    await connection.setContext(mapped, _waitFor(mapped.header));
    if (invalidContexts != _invalidContexts) return;
    // the features may still arrive: the application must then be told
    _tracker?.contextLate = connection.contextChangePending;
    _contextChanged(invalidContexts);
  }

  static String _staleMessage(
    fh.FeatureHubConnection connection,
    fh.StaleCause cause,
  ) => switch (cause) {
    fh.StaleCause.environmentStale =>
      'The FeatureHub environment is stale: features will not be updated '
          'again',
    fh.StaleCause.connectionFailed =>
      '${_rejected(connection)} Features will not be updated again.',
  };

  static String _rejected(fh.FeatureHubConnection connection) =>
      connection.connectsToFeatureHub
      ? 'FeatureHub rejected the API key, or the environment does not exist.'
      : '${connection.sourceDescription} rejected the request.';

  /// The stores that attached to this provider: one that refused may be
  /// another provider's, which goes on using it.
  final _attached = <fh.FeatureStore>[];

  Future<void> _closeStores() async {
    // (each taken as it is closed, as one may close the provider again)
    while (_attached.isNotEmpty) {
      final store = _attached.first;
      _attached.remove(store);
      try {
        await store.close();
      } catch (e, s) {
        _log.warning('A FeatureHub store failed to close', fh.safeError(e), s);
      }
    }
  }

  @override
  Future<void> shutdown() async {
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
          fh.safeError(e),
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
        _log.warning('A value interceptor failed to close', fh.safeError(e), s);
      }
    }
  }

  bool _interceptorsClosed = false;

  @override
  ResolutionDetails<bool> resolveBooleanValue(
    String flagKey,
    bool defaultValue,
    EvaluationContext context,
  ) => _resolve(flagKey, fh.FeatureKind.boolean, defaultValue, context);

  @override
  ResolutionDetails<String> resolveStringValue(
    String flagKey,
    String defaultValue,
    EvaluationContext context,
  ) => _resolve(flagKey, fh.FeatureKind.string, defaultValue, context);

  @override
  ResolutionDetails<int> resolveIntegerValue(
    String flagKey,
    int defaultValue,
    EvaluationContext context,
  ) => _resolve(flagKey, fh.FeatureKind.integer, defaultValue, context);

  @override
  ResolutionDetails<double> resolveDoubleValue(
    String flagKey,
    double defaultValue,
    EvaluationContext context,
  ) => _resolve(flagKey, fh.FeatureKind.double, defaultValue, context);

  @override
  ResolutionDetails<Map<String, Object?>> resolveStructureValue(
    String flagKey,
    Map<String, Object?> defaultValue,
    EvaluationContext context,
  ) => _resolve(flagKey, fh.FeatureKind.object, defaultValue, context);

  ResolutionDetails<T> _resolve<T>(
    String flagKey,
    fh.FeatureKind kind,
    T defaultValue,
    EvaluationContext context,
  ) {
    final connection = _current();
    fh.FeatureHubResolution<T> resolution;

    final invalid = _invalidContext;
    if (invalid != null) {
      return _details(fh.invalidContextResolution(defaultValue, invalid));
    }

    // resolution is synchronous: refresh for the next one. (Also when no
    // features arrived in time, as nothing else asks for them again)
    if (connection != null &&
        (_ready || _lateReady != null) &&
        mode == fh.FeatureHubUpdateMode.passivePolling) {
      _refresh(connection);
    }
    if (connection == null || !_ready) {
      resolution = connection?.repository.readyness == fh.Readyness.Failed
          ? fh.fatalResolution(defaultValue)
          : fh.notReadyResolution(defaultValue);
    } else {
      try {
        // a context change in progress: the features held are the previous
        // context's (resolutions are synchronous, so they cannot wait)
        final changeStarted = connection.contextChangeStartedAt;
        if (connection.contextUnavailable) {
          resolution = fh.contextUnavailableResolution(defaultValue);
        } else if (connection.contextGivenUp ||
            changeStarted != null &&
                DateTime.now().difference(changeStarted) > waitForReady) {
          resolution = fh.contextPendingResolution(defaultValue);
        } else {
          // server-evaluated bundles are already evaluated for the context
          final evaluation = clientEvaluated
              ? connection.repository.evaluate(
                  flagKey,
                  context: fh
                      .mapEvaluationContext(_contextMap(context))
                      .strategyContext,
                )
              : connection.repository.evaluate(flagKey);
          resolution = fh.resolveFromEvaluation(
            flagKey,
            kind,
            defaultValue,
            evaluation,
          );
          if (changeStarted != null) resolution = resolution.asStale();
        }
      } on fh.InvalidContextException catch (e) {
        resolution = fh.invalidContextResolution(defaultValue, e);
      } catch (e, s) {
        _log.warning(
          "FeatureHub evaluation of '$flagKey' failed",
          fh.safeError(e),
          s,
        );
        resolution = fh.generalErrorResolution(defaultValue, e);
      }
    }

    return _details(resolution);
  }

  static ResolutionDetails<T> _details<T>(
    fh.FeatureHubResolution<T> resolution,
  ) => ResolutionDetails<T>(
    value: resolution.value,
    reason: resolution.reason,
    variant: resolution.variant,
    errorCode: _errorCode(resolution.errorCode),
    errorMessage: resolution.errorMessage,
    flagMetadata: resolution.flagMetadata,
  );

  static ErrorCode? _errorCode(fh.ResolutionErrorCode? code) => switch (code) {
    null => null,
    fh.ResolutionErrorCode.providerNotReady => ErrorCode.providerNotReady,
    fh.ResolutionErrorCode.providerFatal => ErrorCode.providerFatal,
    fh.ResolutionErrorCode.flagNotFound => ErrorCode.flagNotFound,
    fh.ResolutionErrorCode.typeMismatch => ErrorCode.typeMismatch,
    fh.ResolutionErrorCode.parseError => ErrorCode.parseError,
    fh.ResolutionErrorCode.invalidContext => ErrorCode.invalidContext,
    fh.ResolutionErrorCode.general => ErrorCode.general,
  };
}
