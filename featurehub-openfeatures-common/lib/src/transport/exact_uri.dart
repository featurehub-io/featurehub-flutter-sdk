/// Requests whose URL is sent exactly as given. Dart's [Uri] rewrites some
/// escapes (`%7E` as `~`, `%41` as `A`, `%e0` as `%E0`), but every SDK sends
/// the same URL, byte for byte, as a CDN keys on it (featurehub-protocol.yaml
/// featurehub_edge.request_url.sent_as_built).
library;

import 'dart:async';

import 'package:dio/dio.dart';

import 'edge_request.dart' show isProtocolHeader, withoutProtocolHeaders;

/// Anything a query can't have: any other character than these, or a `%`
/// that is not an escape. Every SDK encodes exactly these
/// (featurehub_edge.request_url.invalid_characters).
final _invalidInQuery = RegExp(
  r"%(?![0-9A-Fa-f]{2})|[^A-Za-z0-9\-._~!$&()*+,;=:@/?%]",
  unicode: true,
);
final _removedFromQuery = RegExp(r'[\t\n\r]');

String _escape(Match m) => m[0] == "'" ? '%27' : Uri.encodeComponent(m[0]!);

/// A URL's [query] as it is sent: as given, but without tabs and line breaks,
/// and with the characters a query can't have encoded.
String validQuery(String query) => query
    .replaceAll(_removedFromQuery, '')
    .replaceAllMapped(_invalidInQuery, _escape);

/// [text] encoded for a query, as JavaScript's `encodeURIComponent` does, and
/// with a `'` as `%27`, which browsers always send it as
/// (featurehub_edge.request_url.query_encode).
String queryEncode(String text) =>
    Uri.encodeComponent(text).replaceAll("'", '%27');

/// Anything a URL's path can't have: any other character than these, or a
/// `%` that is not an escape.
final _invalidInPath = RegExp(
  r"%(?![0-9A-Fa-f]{2})|[^A-Za-z0-9\-._~!$&'()*+,;=:@/%]",
  unicode: true,
);

/// [url], an absolute URL, parsed, but with its path and query as they are in
/// [url], but for the characters a URL can't have (see [validQuery]). Its
/// fragment is dropped.
///
/// Throws a [FormatException] for one that is not valid, without the URL, as it
/// may hold a password or a token. A host name with a `%` in it is not: it is
/// most likely a mistyped password.
Uri exactUri(String url) {
  try {
    return _exactUri(url);
  } on FormatException catch (e) {
    throw FormatException(e.message);
  }
}

final _scheme = RegExp(r'[A-Za-z][A-Za-z0-9+.\-]*://');

/// Where a browser finds the host of a URL: it takes `\` for `/`, and any
/// number of them after `http:`. Its user and password are included.
final _host = RegExp(
  r'^(?:https?:[/\\]*|[a-z][a-z0-9+.\-]*://|[/\\]{2,})([^/\\?]*)',
  caseSensitive: false,
);

/// What a browser ignores in a URL: spaces and control characters before it,
/// and tabs and line ends anywhere.
final _ignored = RegExp(r'^[\x00-\x20]+|[\t\r\n]');

Uri _exactUri(String url) {
  final text = url.split('#').first;
  final given = _host.firstMatch(text.replaceAll(_ignored, ''))?[1];
  final host = given?.split('@').last ?? '';
  // (an IPv6 address may have one)
  if (host.contains('%') && !host.startsWith('[')) {
    throw const FormatException('The host name is not valid');
  }
  // (a relative one, which browsers take, may have another in its query)
  final authority = _scheme.matchAsPrefix(text)?.end;
  if (authority == null) return Uri.parse(text);
  final slash = text.indexOf(RegExp('[/?]'), authority);
  if (slash < 0) return Uri.parse(text);
  final mark = text.indexOf('?', slash);
  final path = text
      .substring(slash, mark < 0 ? null : mark)
      .replaceAllMapped(_invalidInPath, _escape);
  final query = mark < 0 ? '' : validQuery(text.substring(mark + 1));
  final exact = '${text.substring(0, slash)}$path${mark < 0 ? '' : '?$query'}';
  final parsed = Uri.parse(exact);
  if (parsed.toString() == exact) return parsed;
  return _ExactUri(parsed, exact, path, query);
}

/// A [Uri] that gives its [path] and [query] as they were written. The HTTP
/// clients send those (`dart:io`) or [toString] (browsers).
class _ExactUri implements Uri {
  /// The same URL, as [Uri] rewrites it.
  final Uri _uri;
  final String _text;

  @override
  final String path;

  @override
  final String query;

  _ExactUri(this._uri, this._text, this.path, this.query);

  @override
  String toString() => _text;

  // (it has none)
  @override
  Uri removeFragment() => this;

  @override
  Uri normalizePath() => this;

  // never equal to a Uri with the rewritten URL, which would not be equal to
  // this
  @override
  bool operator ==(Object other) => other is _ExactUri && other._text == _text;

  @override
  int get hashCode => _text.hashCode;

  @override
  String get scheme => _uri.scheme;
  @override
  String get authority => _uri.authority;
  @override
  String get userInfo => _uri.userInfo;
  @override
  String get host => _uri.host;
  @override
  int get port => _uri.port;
  @override
  String get fragment => _uri.fragment;
  @override
  List<String> get pathSegments => _uri.pathSegments;
  @override
  Map<String, String> get queryParameters => _uri.queryParameters;
  @override
  Map<String, List<String>> get queryParametersAll => _uri.queryParametersAll;
  @override
  bool get isAbsolute => _uri.isAbsolute;
  @override
  bool get hasScheme => _uri.hasScheme;
  @override
  bool get hasAuthority => _uri.hasAuthority;
  @override
  bool get hasPort => _uri.hasPort;
  @override
  bool get hasQuery => _uri.hasQuery;
  @override
  bool get hasFragment => _uri.hasFragment;
  @override
  bool get hasEmptyPath => _uri.hasEmptyPath;
  @override
  bool get hasAbsolutePath => _uri.hasAbsolutePath;
  @override
  String get origin => _uri.origin;
  @override
  UriData? get data => _uri.data;
  @override
  bool isScheme(String scheme) => _uri.isScheme(scheme);
  @override
  String toFilePath({bool? windows}) => _uri.toFilePath(windows: windows);
  @override
  Uri resolve(String reference) => _uri.resolve(reference);
  @override
  Uri resolveUri(Uri reference) => _uri.resolveUri(reference);
  @override
  Uri replace({
    String? scheme,
    String? userInfo,
    String? host,
    int? port,
    String? path,
    Iterable<String>? pathSegments,
    String? query,
    Map<String, dynamic>? queryParameters,
    String? fragment,
  }) => _uri.replace(
    scheme: scheme,
    userInfo: userInfo,
    host: host,
    port: port,
    path: path,
    pathSegments: pathSegments,
    query: query,
    queryParameters: queryParameters,
    fragment: fragment,
  );
}

/// [dio], sending the URL of each request exactly as given, and none of the
/// SDK's protocol headers from [dio]'s default headers: everything else (its
/// other options, interceptors and adapter) is [dio]'s.
class ExactUriDio with DioMixin implements Dio {
  final Dio _dio;

  ExactUriDio(this._dio);

  @override
  BaseOptions get options {
    final own = _dio.options;
    return own.headers.keys.any(isProtocolHeader)
        ? own.copyWith(headers: withoutProtocolHeaders(own.headers))
        : own;
  }

  @override
  set options(BaseOptions options) => _dio.options = options;

  @override
  Future<Response<T>> fetch<T>(RequestOptions requestOptions) =>
      _dio.fetch<T>(_ExactUriOptions(requestOptions));

  @override
  void close({bool force = false}) => _dio.close(force: force);
}

/// The name in a request's [Options.extra] of the [CancelToken] to send it
/// with, for a caller (the generated API) that takes only [Options].
const cancelTokenExtra = 'featurehub.cancelToken';

/// A request that is cancelled if the context changes before it is answered
/// (featurehub-protocol.yaml providers.context_change.requests.superseded).
class SupersededRequest {
  /// What the request must be sent with.
  final token = CancelToken();
  final _cancelled = Completer<void>();

  /// Cancels the request, and ends [unlessCancelled] even if the HTTP client
  /// cannot.
  void cancel() {
    if (_cancelled.isCompleted) return;
    _cancelled.complete();
    token.cancel('the context has changed');
  }

  /// Ends when [request] does, or without an error once it is cancelled.
  Future<void> unlessCancelled(Future<void> request) async {
    try {
      await Future.any([request, _cancelled.future]);
    } catch (_) {
      if (!_cancelled.isCompleted) rethrow;
    }
  }
}

class _ExactUriOptions extends RequestOptions {
  _ExactUriOptions(RequestOptions o)
    : super(
        path: o.path,
        data: o.data,
        onReceiveProgress: o.onReceiveProgress,
        onSendProgress: o.onSendProgress,
        cancelToken: o.cancelToken ?? o.extra[cancelTokenExtra] as CancelToken?,
        method: o.method,
        sendTimeout: o.sendTimeout,
        receiveTimeout: o.receiveTimeout,
        connectTimeout: o.connectTimeout,
        queryParameters: o.queryParameters,
        baseUrl: o.baseUrl,
        extra: {...o.extra}..remove(cancelTokenExtra),
        headers: o.headers,
        preserveHeaderCase: o.preserveHeaderCase,
        responseType: o.responseType,
        contentType: o.contentType,
        validateStatus: o.validateStatus,
        receiveDataWhenStatusError: o.receiveDataWhenStatusError,
        followRedirects: o.followRedirects,
        maxRedirects: o.maxRedirects,
        persistentConnection: o.persistentConnection,
        requestEncoder: o.requestEncoder,
        responseDecoder: o.responseDecoder,
        listFormat: o.listFormat,
      ) {
    cancelToken?.requestOptions = this;
  }

  @override
  Uri get uri {
    if (!path.startsWith(RegExp('https?:', caseSensitive: false))) {
      // (refused if its host is not valid: a browser takes //host too)
      exactUri('$baseUrl$path');
      return super.uri;
    }
    // added as super.uri does
    final added = Transformer.urlEncodeQueryMap(queryParameters, listFormat);
    return exactUri(
      added.isEmpty ? path : '$path${path.contains('?') ? '&' : '?'}$added',
    );
  }
}
