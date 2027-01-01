import 'dart:async';

import 'package:dio/dio.dart';
import 'package:featurehub_sse_client/featurehub_sse_client.dart'
    show ReconnectPolicy;
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:rxdart/rxdart.dart';

import '../repository.dart';
import '../transport/api_keys.dart';
import '../transport/featurehub_polling_transport.dart';
import '../transport/featurehub_sse_transport.dart';
import '../transport/featurehub_transport.dart';
import '../transport/polling_limits.dart';
import '../transport/polling_transport.dart';
import '../transport/safe_text.dart';
import '../transport/snapshot_transport.dart';
import 'context_mapper.dart';

final _log = Logger('featurehub_connection');

/// A connection that keeps a [ClientFeatureRepository] up to date, through a
/// [FeatureHubTransport]:
///
/// - With a [host] and [apiKey], it streams or polls FeatureHub Edge. With a
///   client-evaluated API key (containing `*`) every feature's rollout
///   strategies are delivered and evaluated locally for each context (see
///   [ClientFeatureRepository.evaluate]). With a server-evaluated key, Edge
///   evaluates the features for a single context, set with [setContext].
/// - With a [featuresUrl] instead, it never connects to FeatureHub: it polls
///   (or passively refreshes) the features from your own server, through a
///   [FeatureSnapshotClient]. With [sendContext] the server evaluates them
///   for the context, set with [setContext] (as for a server-evaluated key);
///   otherwise their strategies are evaluated locally (as for a
///   client-evaluated key).
/// - With a `transportFactory`, your own transport fetches the features (see
///   [FeatureHubTransport]), from wherever it likes.
/// - With none of these it never fetches features: the repository is filled
///   by other means, such as feature stores, and any rollout strategies the
///   features have are evaluated locally.
class FeatureHubConnection {
  /// The FeatureHub Edge URL, or null if it does not connect to FeatureHub.
  final String? host;

  /// The API key, or null if it does not connect to FeatureHub.
  final String? apiKey;

  /// The URL of your own server's features API, if the features come from
  /// there (see [FeatureSnapshotClient]).
  final String? featuresUrl;

  /// Without an API key (with a [featuresUrl] or a custom transport): true
  /// to send the context, so the source evaluates the features for it.
  final bool sendContext;
  final ClientFeatureRepository repository;

  /// How the features are fetched. By default [FeatureHubUpdateMode.streaming]
  /// from FeatureHub, for a client- or a server-evaluated key alike, and
  /// [FeatureHubUpdateMode.activePolling] from a [featuresUrl] (which is only
  /// polled). The providers always give one: the client provider polls
  /// passively unless told otherwise, and the server provider streams.
  final FeatureHubUpdateMode mode;
  final Duration pollInterval;

  /// Headers sent with every request: to FeatureHub (polling, and streaming
  /// except in browsers, whose `EventSource` cannot send them) and to
  /// [featuresUrl]. Custom transports are given them too.
  final Map<String, String> headers;

  /// True if features are evaluated locally: a client-evaluated [apiKey]; a
  /// [featuresUrl] or custom transport without [sendContext]; or no source.
  final bool clientEvaluated;

  /// True if the transport was given rather than built in.
  final bool customTransport;
  late final FeatureHubTransport _transport;
  String? _contextHeader;

  /// The context whose features the repository holds.
  String? _heldHeader;

  /// The [ClientFeatureRepository.fullSetsReceived] that [_heldHeader] is for.
  int _heldSets = 0;

  /// The [ClientFeatureRepository.sourceSetsReceived] when this was made, or
  /// the context last changed: any after it are this connection's answer.
  int _setsBefore = 0;

  /// As [_setsBefore], when this was made.
  int _setsWhenMade = 0;

  /// Whether [setContext], or the connection this one replaces, has given a
  /// context.
  bool _contextSet = false;

  /// True once this is closed: no wait for a context goes on after it. (Not a
  /// future: what waits for one is kept until it completes, so each wait would
  /// be kept until this is closed.)
  final _closed = BehaviorSubject.seeded(false);

  /// The open connection of each repository, which another one made for it
  /// replaces.
  static final _open = Expando<FeatureHubConnection>();

  /// The last connection made with each transport: an application may give the
  /// same one again.
  static final _users = Expando<FeatureHubConnection>();

  /// The last connection made for each repository, open or closed.
  static final _last = Expando<FeatureHubConnection>();

  /// What is called for each repository when a context is given again.
  static final _givenAgain = Expando<void Function(String? header)>();

  /// Has [told] called with the context's header when [setContext] is given the
  /// context that [repository]'s connection has already: no change handler of
  /// its [ClientContext] is, as nothing changes. For a provider, which may be
  /// about to ask for another that a flag was read with earlier.
  static void onContextGivenAgain(
    ClientFeatureRepository repository,
    void Function(String? header) told,
  ) => _givenAgain[repository] = told;

  /// The repositories that have had a connection, open or closed.
  static final _connected = Expando<bool>();

  /// The open connection of [repository], if it has one: the one that has
  /// replaced any other made for it.
  static FeatureHubConnection? openFor(ClientFeatureRepository repository) =>
      _open[repository];

  /// The refreshes being waited for, which [close] ends.
  final _refreshes = <Completer<void>>{};
  DateTime? _contextChangedAt;
  int _contextRequests = 0;
  bool _contextRequestErred = false;
  bool _started = false;

  /// [connectTimeout] limits how long establishing a connection may take
  /// (in browsers, only for polling: `EventSource` connections are controlled
  /// by the browser). [requestTimeout] limits how long a polling request may
  /// take, or how long a streaming connection attempt waits for the stream to
  /// open (a streaming attempt that times out is retried according to
  /// [reconnectPolicy]). [readTimeout] limits how long an open streaming
  /// connection may go without data before it is dropped and reconnected
  /// (`dart:io` only); FeatureHub may send nothing for up to 5 minutes, so a
  /// shorter one is warned about. All default to waiting indefinitely.
  ///
  /// [dio] makes the polling requests (to FeatureHub or [featuresUrl]) and
  /// [httpClient] the streaming connections (on `dart:io`), for example
  /// configured with a proxy; by default they are created (with
  /// [connectTimeout], which does not apply to those given).
  ///
  /// [transportFactory] replaces the built-in transports with your own (see
  /// [FeatureHubTransport]); [transport] gives one directly (for tests).
  ///
  /// A [repository] has one connection: if it still has an open one, this
  /// replaces it, and closes it.
  ///
  /// Throws an [ArgumentError] for a [featuresUrl] together with a [host] or
  /// [apiKey], or with [FeatureHubUpdateMode.streaming] for the built-in
  /// transport (your server is polled).
  FeatureHubConnection({
    this.host,
    this.apiKey,
    this.featuresUrl,
    this.sendContext = true,
    this.headers = const {},
    ClientFeatureRepository? repository,
    FeatureHubUpdateMode? mode,
    this.pollInterval = const Duration(seconds: 30),
    ReconnectPolicy reconnectPolicy = defaultReconnectPolicy,
    Duration? connectTimeout,
    Duration? requestTimeout,
    Duration? readTimeout,
    Dio? dio,
    http.Client? httpClient,
    FeatureHubTransportFactory? transportFactory,
    FeatureHubTransport? transport,
  }) : repository = repository ?? ClientFeatureRepository(),
       mode =
           mode ??
           (featuresUrl == null
               ? FeatureHubUpdateMode.streaming
               : FeatureHubUpdateMode.activePolling),
       customTransport = transportFactory != null || transport != null,
       clientEvaluated = apiKey != null
           ? isClientEvaluatedKeys([apiKey])
           : featuresUrl != null ||
                 transportFactory != null ||
                 transport != null
           ? !sendContext
           : true {
    final host = this.host;
    final apiKey = this.apiKey;
    final featuresUrl = this.featuresUrl;
    final builtIn = !customTransport;
    if (featuresUrl != null) {
      if (host != null || apiKey != null) {
        throw ArgumentError(
          'A featuresUrl cannot be used with a host or apiKey',
          'featuresUrl',
        );
      }
      if (this.mode == FeatureHubUpdateMode.streaming && builtIn) {
        throw ArgumentError(
          'Features from a featuresUrl are polled: use activePolling or '
              'passivePolling',
          'mode',
        );
      }
    }

    if (this.mode != FeatureHubUpdateMode.streaming) {
      // zero polls once; otherwise at least 5 seconds
      validatePollInterval(pollInterval);
    }

    if (!clientEvaluated) {
      this.repository.clientContext.restrictToOneUser();
      // this replaces another connection, which was for the same user: what
      // the repository holds is for the context that one had
      // (a store's features have no context of their own: the connection knows)
      if (_last[this.repository]?._held ?? this.repository.sourceContext case (
        :final header,
      )) {
        _contextHeader = _heldHeader = header;
        _heldSets = this.repository.fullSetsReceived;
        _contextSet = true;
      }
    }
    final target = FeatureHubTransportTarget(
      repository: this.repository,
      host: host,
      apiKey: apiKey,
      featuresUrl: featuresUrl,
      mode: this.mode,
      pollInterval: pollInterval,
      headers: headers,
      reconnectPolicy: reconnectPolicy,
      connectTimeout: connectTimeout,
      requestTimeout: requestTimeout,
      readTimeout: readTimeout,
      dio: dio,
      httpClient: httpClient,
      sendsContext: !clientEvaluated,
    );
    final (made, tellRepository) = this.repository.whileMaking(
      () => transport ?? transportFactory?.call(target) ?? _builtIn(target),
    );
    _transport = made;

    // (first, so that the one this replaces does not close it, if it is the
    // same transport)
    _users[_transport] = this;
    replacedTargets[target] = () {
      final newest = _open[this.repository];
      return newest != null && !identical(newest._transport, _transport);
    };
    // nothing the one this replaces still brings is used
    _open[this.repository]?.close().catchError((Object e, StackTrace s) {
      _log.warning('A connection failed to close', safeError(e), s);
    }).ignore();
    if (_connected[this.repository] ?? false) {
      this.repository.connectionReplaced();
      // the user's context may have changed since: the features held are then
      // not the ones this will bring
      if (_contextSet &&
          this.repository.clientContext.generateHeader() != _heldHeader) {
        _contextChangedAt = DateTime.now();
        this.repository.contextChanging();
      }
    }
    _connected[this.repository] = true;
    _open[this.repository] = this;
    _last[this.repository] = this;
    _setsBefore = _setsWhenMade = this.repository.sourceSetsReceived;
    tellRepository();
  }

  /// The built-in transport for [target]:
  ///
  /// - a host and an API key: FeatureHub, by [FeatureHubSseTransport] when
  ///   streaming, or [FeatureHubPollingTransport] for active or passive
  ///   polling;
  /// - no API key, and a features URL: your own server, by
  ///   [FeatureSnapshotTransport] (active or passive polling only);
  /// - neither: none (the repository is filled by stores).
  static FeatureHubTransport _builtIn(FeatureHubTransportTarget target) {
    if (target.host != null && target.apiKey != null) {
      return target.mode == FeatureHubUpdateMode.streaming
          ? FeatureHubSseTransport(target)
          : FeatureHubPollingTransport(target);
    }
    if (target.featuresUrl != null) return FeatureSnapshotTransport(target);
    return const _NoTransport();
  }

  /// True if this connects to FeatureHub (it has a [host] and an [apiKey]).
  bool get connectsToFeatureHub => host != null && apiKey != null;

  /// What the features are fetched from, for messages: FeatureHub, your
  /// server, your transport, or nothing (the stores).
  String get sourceDescription => customTransport
      ? 'The features transport'
      : connectsToFeatureHub
      ? 'FeatureHub'
      : featuresUrl != null
      ? 'The features server (${safeUrl(featuresUrl!)})'
      : 'The feature stores';

  /// Starts fetching features. With a server-evaluated key, [context] is the
  /// context to fetch them for. If [setContext] was called before this for
  /// another context, this changes the context, as [setContext] does.
  ///
  /// The [context] says which user this connection is for, and no other is
  /// accepted after it ([AnotherUserException]): one with no user key is an
  /// anonymous user's. If [userKnown] is false, one with no user key is not
  /// anyone's yet, and the next context says who the user is.
  ///
  /// [storedContext] is the context that features a store has already loaded
  /// are for, if the user's own context may have changed since. If it is not
  /// [context], they are only the previous context's, as after [setContext].
  ///
  /// A connection made with the [repository] of another replaces it, and with
  /// a server-evaluated key is for the same one user.
  /// Without a [context] it fetches the features for the one the user has now.
  /// If this has itself been replaced, the newest one is started instead.
  ///
  /// Started again, it does nothing more, except with a poll interval of zero:
  /// if no request of this connection's has succeeded yet, it makes one more, as
  /// nothing else would. With a server-evaluated key that is for the context the
  /// user has now.
  Future<void> start({
    MappedContext? context,
    bool userKnown = true,
    MappedContext? storedContext,
  }) async {
    if (_replacedBy case final newest?) {
      if (!newest._started) {
        return newest.start(
          context: context,
          userKnown: userKnown,
          storedContext: storedContext,
        );
      }
      if (context != null) {
        await newest.setContext(context, Duration.zero, userKnown: userKnown);
      }
      return;
    }
    if (_started) return _initialisedAgain();
    if (context != null) {
      repository.clientContext.checkUser(context.userkey, userKnown: userKnown);
    }
    _started = true;
    // features fetched before this are those of setContext's context
    final header = context != null
        ? context.header
        : repository.clientContext.generateHeader();
    final changed = !clientEvaluated && _contextSet && header != _contextHeader;
    final stored =
        !clientEvaluated &&
        context != null &&
        !_contextSet &&
        storedContext != null &&
        storedContext.header != context.header;
    if (stored) _contextHeader = storedContext.header;
    // (otherwise features a store already gave count as this context's)
    if (_contextSet || stored) _noteHeld();
    if (changed || stored) {
      _setsBefore = repository.sourceSetsReceived;
      _contextChangedAt = DateTime.now();
      repository.contextChanging();
    }
    // (without a [context], the one built before this is what is sent)
    if (!clientEvaluated && !stored) _contextHeader = header;
    if (!clientEvaluated && context != null) {
      context.applyTo(repository.clientContext);
      _contextHeader = header;
      repository.clientContext.build(userKnown: userKnown);
    }
    final request = _contextRequests;
    final started = _transport.start().catchError((Object e, StackTrace s) {
      // (asked for again when the application next gives the context)
      if (request == _contextRequests) _contextRequestErred = true;
      Error.throwWithStackTrace(e, s);
    });
    // a transport whose features are still fresh would not ask for these
    await (changed ? Future.wait([started, _requestContext()]) : started);
  }

  Future<void> _initialisedAgain() async {
    if (!onlyRequestFailed) return;
    // (once any request of this connection's has succeeded, only asking for a
    // context itself, with setContext, asks again)
    if (repository.sourceSetsReceived != _setsWhenMade) return;
    if (_closed.value || connectionFailed || environmentStale) return;
    final asked = _requestContext();
    // (with a store's features in use, nothing waits for it, as at the start)
    if (repository.readyness != Readyness.Ready) return asked;
    asked.ignore();
  }

  /// Whether this connection's source has sent a full set, since the context
  /// last changed: not a store, nor the connection this replaced.
  bool get _answered => repository.sourceSetsReceived != _setsBefore;

  /// The connection that has replaced this one, which is closed: it is asked
  /// for what this one would be.
  FeatureHubConnection? get _replacedBy =>
      _closed.value ? _open[repository] : null;

  /// A full set is for the context that was current when it arrived: called
  /// before the context changes, and before [_heldHeader] is used. (An event
  /// would come too late, perhaps after the next change.)
  void _noteHeld() {
    final sets = repository.fullSetsReceived;
    if (sets == _heldSets) return;
    _heldSets = sets;
    _heldHeader = _contextHeader;
  }

  /// The context whose features the repository holds, a store's included; null
  /// if there are none, or this was never given a context.
  ({String? header})? get _held {
    if (clientEvaluated || !_started && !_contextSet) return null;
    if (repository.fullSetsReceived == 0) return null;
    _noteHeld();
    return (header: _heldHeader);
  }

  /// [start]s, then waits until the repository has features or has failed, for
  /// at most [timeout] in all: a transport whose [start] waits for a server
  /// that never answers does not lengthen it. Returns the readiness at that
  /// point. Throws if the transport cannot start.
  ///
  /// With a poll interval of zero it ends as soon as the only request has
  /// failed ([onlyRequestFailed]).
  ///
  /// If this has already started, a [context] that differs from the current
  /// one changes it, as [setContext] does.
  Future<Readyness> startAndWait(
    Duration timeout, {
    MappedContext? context,
    bool userKnown = true,
    MappedContext? storedContext,
  }) async {
    if (_replacedBy case final newest?) {
      return newest.startAndWait(
        timeout,
        context: context,
        userKnown: userKnown,
        storedContext: storedContext,
      );
    }
    // (a client-evaluated key's contexts change nothing here: it waits, below)
    if (_started && context != null && !clientEvaluated) {
      return setContext(context, timeout, userKnown: userKnown);
    }
    final watch = Stopwatch()..start();
    final started = start(
      context: context,
      userKnown: userKnown,
      storedContext: storedContext,
    );
    var timedOut = false;
    await started.timeout(timeout, onTimeout: () => timedOut = true);
    if (timedOut) {
      // (the caller has gone: only the log can say it failed after all)
      started.catchError((Object e, StackTrace s) {
        _log.warning('$sourceDescription did not start', safeError(e), s);
      }).ignore();
      return repository.readyness;
    }
    var left = timeout - watch.elapsed;
    if (left.isNegative) left = Duration.zero;
    // (Stale, but not for good: those held are from before the last connection
    // stopped, or another context's, and this one's are on their way)
    final awaited =
        repository.readyness == Readyness.Stale &&
        !connectionFailed &&
        !environmentStale;
    final arrived = awaited ? _contextArrived(left) : waitForReady(left);
    return _untilOnlyRequestFails(arrived);
  }

  /// Waits for the features to have [arrived], or, if the poll interval is
  /// zero, until their request has failed: nothing asks again.
  Future<Readyness> _untilOnlyRequestFails(Future<Readyness> arrived) =>
      switch (_transport) {
        final PollingTransport polling when polling.interval == Duration.zero =>
          Future.any([
            arrived,
            polling.idle.then((_) {
              if (!onlyRequestFailed) return arrived;
              _contextGivenUp = true;
              return repository.readyness;
            }),
          ]),
        _ => arrived,
      };

  bool _contextGivenUp = false;

  /// True if the context change in progress ([contextChangePending]) has been
  /// given up on, as its only request failed ([onlyRequestFailed]): the
  /// features held are not to be used any more. Asking for the context again
  /// does not change that until its features arrive.
  bool get contextGivenUp => contextChangePending && _contextGivenUp;

  /// Waits until the repository has features (readiness [Readyness.Ready],
  /// or [Readyness.Stale] if the source stopped for good with them) or has
  /// failed, for at most [timeout]. Returns the readiness at that point.
  ///
  /// With passive polling it asks for the features again, at most once an
  /// interval, for as long as it waits. It ends if this is closed meanwhile.
  Future<Readyness> waitForReady(Duration timeout) async {
    final current = repository.readyness;
    if (current != Readyness.NotReady) return current;
    return _asking(
      Rx.merge<Object>([
        repository.readynessStream.where((r) => r != Readyness.NotReady),
        _closed.where((closed) => closed),
        TimerStream(true, timeout),
      ]).first.then((_) => repository.readyness),
    );
  }

  /// Waits for [features], asking for them again meanwhile (see
  /// [PollingTransport.askingAgain]).
  Future<T> _asking<T>(Future<T> features) => switch (_transport) {
    final PollingTransport polling => polling.askingAgain(features),
    _ => features,
  };

  /// True once the connection has failed for good
  /// ([ClientFeatureRepository.connectionFailed]).
  bool get connectionFailed => repository.connectionFailed;

  /// True once FeatureHub has said the environment is stale
  /// ([ClientFeatureRepository.environmentStale]).
  bool get environmentStale => repository.environmentStale;

  /// Emits false, then true once the connection fails for good: told at
  /// once to a listener added later, and after the readiness change it
  /// causes. With [environmentStaleStream], the only reliable signal that
  /// the source has stopped (readiness may already be Stale for a context
  /// change).
  Stream<bool> get connectionFailedStream => repository.connectionFailedStream;

  /// Emits false, then true once the environment is stale (as
  /// [connectionFailedStream]).
  Stream<bool> get environmentStaleStream => repository.environmentStaleStream;

  /// True while a context change is in progress: the features are sent the
  /// context ([clientEvaluated] is false), the context has changed, and the
  /// new context's features have not arrived yet. The features held are then
  /// the previous context's, and MUST NOT be resolved as the new one's (see
  /// [setContext]). False once the source has stopped for good, as nothing
  /// more can be fetched (see [contextUnavailable]).
  bool get contextChangePending =>
      !clientEvaluated &&
      repository.contextChangeInProgress &&
      repository.readyness == Readyness.Stale &&
      !repository.connectionFailed &&
      !repository.environmentStale;

  /// True when the source has stopped for good and the context is not the
  /// one whose features are held: nothing can fetch the features for it, so
  /// they are unavailable, and the held ones MUST NOT be resolved for it.
  /// Changing back to the held context makes it false again.
  bool get contextUnavailable {
    _noteHeld();
    return !clientEvaluated &&
        (repository.connectionFailed || repository.environmentStale) &&
        _contextHeader != _heldHeader;
  }

  /// When the context change in progress ([contextChangePending]) started,
  /// or null if there is none.
  DateTime? get contextChangeStartedAt =>
      contextChangePending ? _contextChangedAt : null;

  /// Whether [context] is the one last asked for: any other makes a request
  /// of its own ([setContext]).
  bool isCurrentContext(MappedContext context) =>
      clientEvaluated || context.header == _contextHeader;

  /// Server-evaluated keys: fetches the features for [context] (if it differs
  /// from the current one) and waits, for at most [timeout], for them.
  /// Returns the readiness afterwards: [Readyness.Ready] once the context's
  /// features have arrived. Does nothing for client-evaluated keys.
  ///
  /// A server-evaluated key means one user, one connection and one context:
  /// this is for a change to that user's own attributes, never for another
  /// user. A context with another user key, or without the user's, throws an
  /// [AnotherUserException] and changes nothing: close this and create a new
  /// connection for another user.
  ///
  /// The connection holds features for one context at a time. While a
  /// context change is in progress ([contextChangePending]) readiness is
  /// [Readyness.Stale]: the old context's features are still held, but they
  /// are not the new context's. The new context's features make it
  /// [Readyness.Ready]. Called again for the context whose features are still
  /// awaited, it waits again (for at most [timeout]), and if their request
  /// has failed (even if a store has given some since) asks for them again,
  /// unless [askAgain] is false (for a caller
  /// that is not the application asking: a flag being resolved). Meanwhile
  /// passive polling asks again by itself, at most once an interval; with an
  /// interval of zero nothing does, so it stops waiting once the request has
  /// failed ([contextGivenUp]). If the context is changed again meanwhile, it waits for the newest context's
  /// features, still for at most its own [timeout]. It stops waiting if the
  /// source stops for good, or this is closed, meanwhile. Once the source has
  /// stopped for good ([ClientFeatureRepository.connectionFailed],
  /// [ClientFeatureRepository.environmentStale]) nothing can be fetched: it
  /// only records the context, and the last features are kept for the
  /// context they belong to ([contextUnavailable] for any other).
  ///
  /// [userKnown] is as for [start]: false if a [context] with no user key does
  /// not say that the user is anonymous.
  Future<Readyness> setContext(
    MappedContext context,
    Duration timeout, {
    bool askAgain = true,
    bool userKnown = true,
  }) async {
    if (clientEvaluated) return repository.readyness;
    if (_replacedBy case final newest?) {
      return newest.setContext(
        context,
        timeout,
        askAgain: askAgain,
        userKnown: userKnown,
      );
    }
    repository.clientContext.checkUser(context.userkey, userKnown: userKnown);
    final header = context.header;
    _noteHeld();
    final given = _started || _contextSet;
    _contextSet = true;
    if (repository.connectionFailed || repository.environmentStale) {
      _contextHeader = header;
      // (a connection that replaces this one asks for it)
      context.applyTo(repository.clientContext);
      repository.clientContext.build(userKnown: userKnown);
      return repository.readyness;
    }

    // (one that replaces another may hold this context's features, and yet have
    // been about to ask for a later one's)
    if (header == _contextHeader &&
        header == repository.clientContext.generateHeader()) {
      _givenAgain[repository]?.call(header);
      final none = given && repository.readyness == Readyness.NotReady;
      if (!contextChangePending && !none) {
        // a store's features, or those of the connection this replaced, are
        // this context's, but are not this one's answer: they stay in use while
        // it is asked again
        if (askAgain && given && !_answered && _contextRequestFailed) {
          if (repository.readyness != Readyness.Ready) {
            return _askForContext(_contextArrived(timeout));
          }
          _requestContext().catchError((Object e, StackTrace s) {
            _log.warning(
              '$sourceDescription did not give the context\'s features',
              safeError(e),
              s,
            );
          }).ignore();
        }
        return repository.readyness;
      }
      // still waiting for this context's features (or for any): wait again
      if (!askAgain && onlyRequestFailed) return repository.readyness;
      final arrived = _contextArrived(timeout);
      return askAgain && _contextRequestFailed
          ? _askForContext(arrived)
          : _untilOnlyRequestFails(arrived);
    }
    _contextHeader = header;
    _contextChangedAt = DateTime.now();
    _contextGivenUp = false;
    _setsBefore = repository.sourceSetsReceived;

    repository.contextChanging();
    // readiness is not Ready now, so the next Ready is the new context's
    final refreshed = _contextArrived(timeout);

    context.applyTo(repository.clientContext);
    final requests = _contextRequests;
    repository.clientContext.build(userKnown: userKnown);
    // a handler told of it has changed the context again, and that one has been
    // asked for: this waits for its features
    if (requests != _contextRequests) return _untilOnlyRequestFails(refreshed);
    return _askForContext(refreshed);
  }

  /// Has the transport fetch the context's features, and waits for them to
  /// have [arrived]. If the context changes again meanwhile, an error is only
  /// the earlier context's: this goes on waiting, for the newest one's.
  Future<Readyness> _askForContext(Future<Readyness> arrived) async {
    // a transport may only return once it has the features (a poll): the
    // wait is still bounded
    // (before it is made: the transport may have the context changed again)
    final request = _contextRequests + 1;
    final changed = _requestContext();
    try {
      await Future.any<Object?>([changed, arrived]);
    } catch (_) {
      if (request == _contextRequests) rethrow;
    } finally {
      // an error once the wait is over is not this call's
      changed.ignore();
    }
    return _untilOnlyRequestFails(arrived);
  }

  Future<void> _requestContext() {
    final request = ++_contextRequests;
    _contextRequestErred = false;
    return _transport.contextChanged().catchError((Object e, s) {
      if (request == _contextRequests) _contextRequestErred = true;
      Error.throwWithStackTrace(e, s as StackTrace);
    });
  }

  /// True if the context's features were asked for and will not come: a poll
  /// that failed, or a transport of the application's own that threw. (A
  /// stream reconnects by itself.)
  bool get _contextRequestFailed => switch (_transport) {
    final PollingTransport polling => polling.lastRequestFailed,
    _ => _contextRequestErred,
  };

  /// The readiness once the context's features arrive, the source stops for
  /// good or this is closed, or after [timeout].
  Future<Readyness> _contextArrived(Duration timeout) => _asking(
    Rx.merge<Object>([
      repository.readynessStream.where(
        (r) => r == Readyness.Ready || r == Readyness.Failed,
      ),
      repository.connectionFailedStream.where((failed) => failed),
      repository.environmentStaleStream.where((stale) => stale),
      _closed.where((closed) => closed),
      TimerStream(true, timeout),
    ]).first.then((_) => repository.readyness),
  );

  /// Passive polling: fetches the features if they are older than
  /// [pollInterval]. Does nothing in the other modes. It no longer waits once
  /// this is closed.
  Future<void> refreshIfStale() {
    if (_closed.value) return Future.value();
    final refreshed = _transport.refreshIfStale();
    final refresh = Completer<void>();
    _refreshes.add(refresh);
    refreshed.then(
      (_) {
        if (_refreshes.remove(refresh)) refresh.complete();
      },
      onError: (Object e, StackTrace s) {
        if (_refreshes.remove(refresh)) refresh.completeError(e, s);
      },
    );
    return refresh.future;
  }

  /// Whether the last request failed and nothing will ask again by itself, as
  /// the poll interval is zero.
  bool get onlyRequestFailed => switch (_transport) {
    final PollingTransport polling =>
      polling.interval == Duration.zero && polling.lastRequestFailed,
    _ => false,
  };

  Future<void> close() async {
    _closed.value = true;
    if (identical(_open[repository], this)) _open[repository] = null;
    for (final refresh in _refreshes) {
      refresh.complete();
    }
    _refreshes.clear();
    // (again if this already was, as it may have been starting; but not one the
    // application has given to another connection since)
    if (identical(_users[_transport], this)) await _transport.close();
  }
}

/// No connection to FeatureHub: the repository is filled by other means.
class _NoTransport implements FeatureHubTransport {
  const _NoTransport();

  @override
  Future<void> start() async {}

  @override
  Future<void> contextChanged() async {}

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async {}
}
