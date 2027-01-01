import 'dart:async';

import 'package:dio/dio.dart';
import 'package:featurehub_client_api/api.dart';
import 'package:logging/logging.dart';

import '../feature_snapshot.dart';
import '../repository.dart';
import 'featurehub_transport.dart';
import 'edge_request.dart';
import 'exact_uri.dart';
import 'polling_transport.dart';
import 'safe_text.dart';

final _log = Logger('featurehub_snapshot_client');

/// Fetches the features from your own server rather than from FeatureHub:
/// from an API that serves a [FeatureSnapshot], such as the server SDK
/// example's `GET /features` (built by the server SDK's snapshot store).
/// [FeatureSnapshotTransport] polls (or passively refreshes) through it.
///
/// - With [sendContext], the repository's client context is sent as query
///   parameters (`userkey`, and the other attributes; a list is a repeated
///   parameter), added to any already in [url], so the server evaluates the
///   features for it. Otherwise no context is sent, and the server is
///   expected to give the features as they are, rollout strategies included,
///   to be evaluated locally.
/// - The response is a snapshot, `{"sha": ..., "features": [...]}` (or just
///   the list of features), loaded as a full set of features.
/// - Its `ETag` is sent back as `If-None-Match` (for the same URL), so the
///   server can answer `304 Not Modified` while the features are unchanged.
/// - A 4xx response (other than 429) means the server has rejected
///   the request: the repository is marked failed and no further requests
///   are made. Other errors are thrown, and a later request may succeed.
class FeatureSnapshotClient {
  /// The API serving the features.
  final Uri url;

  final ClientFeatureRepository repository;

  /// True to send the client context as query parameters.
  final bool sendContext;

  /// Headers sent with each request, for example for authentication.
  final Map<String, String> headers;

  /// How long a response is fresh: [request] does nothing (unless forced)
  /// until this long after the previous request started.
  final Duration interval;

  /// How long a whole request may take (null: indefinitely).
  final Duration? requestTimeout;

  final Dio _dio;
  String? _etag;
  Uri? _etagUrl;

  /// The context as it is now: each change counts, even one back to an earlier
  /// context.
  int get _context => sendContext ? repository.clientContext.changes : 0;
  int _etagContext = 0;
  DateTime _nextRequest = DateTime.fromMillisecondsSinceEpoch(0);
  bool _dead = false;
  bool _closed = false;

  /// The requests being made, and the context each is for.
  final _sent = <SupersededRequest, int>{};

  FeatureSnapshotClient(
    String url,
    this.repository, {
    this.sendContext = true,
    this.headers = const {},
    this.interval = Duration.zero,
    Duration? connectTimeout,
    this.requestTimeout,
    Dio? dio,
  }) : url = exactUri(url),
       _dio = ExactUriDio(
         dio ??
             Dio(
               BaseOptions(
                 connectTimeout: connectTimeout,
                 receiveTimeout: requestTimeout,
               ),
             ),
       ) {
    if (sendContext) repository.clientContext.restrictToOneUser();
  }

  int _requestsMade = 0;

  /// How many requests have been sent.
  int get requestsMade => _requestsMade;

  /// True once the server has rejected a request (a 4xx response).
  bool get isConnectionDead => _dead;

  /// When [request] next fetches without being forced.
  DateTime get nextRequestAllowed => _nextRequest;

  /// Makes no more requests, and drops the answer to one being made: another
  /// connection may have replaced this one.
  void close() => _closed = true;

  /// Cancels the requests for an earlier context: their answers would be
  /// ignored, and the new context's request may be waiting for them.
  void cancelSuperseded() {
    for (final MapEntry(key: request, value: context) in [..._sent.entries]) {
      if (context != _context) request.cancel();
    }
  }

  /// The `ETag` of the features last loaded.
  String? get etag => _etag;

  /// Forgets the [etag], so the next request gets the features even if they
  /// have not changed. A context change does this: the repository is waiting
  /// for the features, and a 304 would not give it any.
  void forgetEtag() {
    _etag = null;
    _etagUrl = null;
  }

  /// The URL requested: [url], with the client context if [sendContext],
  /// sorted by name. An attribute replaces a parameter of its name in [url],
  /// whose others are as they were given. Every SDK builds the same one, as a
  /// cache keys on it (feature-snapshot-protocol.yaml
  /// client.request.url_construction).
  Uri get requestUrl {
    if (!sendContext) return url;
    final attributes = repository.clientContext.attributes;
    if (attributes.isEmpty) return url;
    final (base, own) = splitUrl('$url', without: {...attributes.keys});
    final context = [
      for (final MapEntry(:key, :value) in attributes.entries)
        if (value.isNotEmpty) (name: queryEncode(key), values: value),
    ]..sort((a, b) => a.name.compareTo(b.name));
    final query = [
      if (own.isNotEmpty) own,
      for (final (:name, :values) in context)
        for (final value in values) '$name=${queryEncode(value)}',
    ].join('&');
    return exactUri(query.isEmpty ? base : '$base?$query');
  }

  /// Fetches the features, unless the previous response is still fresh (see
  /// [interval]) or [force] is true.
  Future<void> request({bool force = false}) =>
      withSafeErrors(() => _request(force: force));

  Future<void> _request({required bool force}) async {
    if (_dead || _closed) return;
    final started = DateTime.now();
    if (!force && started.isBefore(_nextRequest)) return;
    _requestsMade++;

    final uri = requestUrl;
    // (for the context the features were fetched for, and no other since)
    final context = _context;
    if (uri != _etagUrl || context != _etagContext) forgetEtag();
    final etag = _etag;
    final request = SupersededRequest();

    Future<Response<String>> fetch() => _dio.getUri<String>(
      uri,
      cancelToken: request.token,
      options: Options(
        headers: {
          'accept': 'application/json',
          ...withoutProtocolHeaders(headers),
          'if-none-match': ?etag,
        },
        responseType: ResponseType.plain,
        validateStatus: (_) => true,
      ),
    );

    final limit = requestTimeout;
    Response<String>? response;
    _sent[request] = context;
    try {
      final sent = fetch().then<void>((r) => response = r);
      final done = request.unlessCancelled(sent);
      await (limit == null ? done : done.timeout(limit));
    } finally {
      _sent.remove(request);
    }

    // closed, and perhaps replaced, or the context changed while waiting:
    // these features are for the old one
    if (_closed || requestUrl != uri || _context != context) return;

    final answer = response;
    if (answer == null) return;
    final status = answer.statusCode ?? 0;
    if (status == 304) {
      _nextRequest = started.add(interval);
      return;
    }
    if (status == 200) {
      // decoded here (a format error leaves the repository as it was), and
      // given to the repository as a full set; no SHA is computed
      final snapshot = FeatureSnapshot.from(answer.data);
      repository.notify(SSEResultState.features, snapshot.features);
      final sha = snapshot.sha;
      // the server's ETag; else the body's sha; with neither, none
      _etag = answer.headers.value('etag') ?? (sha == null ? null : '"$sha"');
      _etagUrl = uri;
      _etagContext = context;
      _nextRequest = started.add(interval);
      return;
    }
    // every 4xx but 429 (rate limiting, which your server or a gateway may
    // do) is permanent
    if (status >= 400 && status < 500 && status != 429) {
      _log.warning(
        'featurehub: ${safeUrl('$url')} rejected the request ($status); no further '
        'requests will be made.',
      );
      _dead = true;
      repository.notify(SSEResultState.failure, null);
      return;
    }
    throw StateError('Fetching features from ${safeUrl('$url')} gave $status');
  }
}

/// Polls your own server's features API (see [FeatureSnapshotClient]),
/// actively or passively (see [PollingTransport]): the transport a
/// connection with a `featuresUrl` and no API key uses. It never connects to
/// FeatureHub, and does not stream: only [FeatureHubUpdateMode.activePolling]
/// and [FeatureHubUpdateMode.passivePolling] are supported.
class FeatureSnapshotTransport extends PollingTransport {
  /// The client making the requests.
  final FeatureSnapshotClient client;

  /// Polls [FeatureHubTransportTarget.featuresUrl], which must be set,
  /// sending the context if [FeatureHubTransportTarget.sendsContext]. Throws an
  /// [ArgumentError] for [FeatureHubUpdateMode.streaming].
  FeatureSnapshotTransport(FeatureHubTransportTarget target)
    : client = FeatureSnapshotClient(
        _url(target),
        target.repository,
        sendContext: target.sendsContext,
        headers: target.headers,
        interval: target.pollInterval,
        connectTimeout: target.connectTimeout,
        requestTimeout: target.requestTimeout,
        dio: target.dio,
      ),
      super(
        target.repository,
        target.pollInterval,
        active: target.mode == FeatureHubUpdateMode.activePolling,
      );

  static String _url(FeatureHubTransportTarget target) {
    final url = target.featuresUrl;
    if (url == null) {
      throw ArgumentError(
        'The snapshot transport requires a featuresUrl',
        'featuresUrl',
      );
    }
    if (target.mode == FeatureHubUpdateMode.streaming) {
      throw ArgumentError(
        'Features from a featuresUrl are polled: use activePolling or '
            'passivePolling',
        'mode',
      );
    }
    return url;
  }

  @override
  Future<void> fetch({bool force = false}) => client.request(force: force);

  @override
  Future<void> contextChanged() {
    client.cancelSuperseded();
    client.forgetEtag();
    return super.contextChanged();
  }

  @override
  Future<void> close() {
    client.close();
    return super.close();
  }

  @override
  int get requestsMade => client.requestsMade;

  @override
  bool get isDead => client.isConnectionDead;

  @override
  Duration get currentInterval => interval;
}
