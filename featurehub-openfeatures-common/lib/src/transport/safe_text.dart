/// What the SDK may log, or tell the application in an error or event: never
/// a URL's query, its user and password, or an API key, as they can hold the
/// user's context and tokens (featurehub-protocol.yaml
/// featurehub_edge.request_url.in_logs).
library;

import 'package:dio/dio.dart';
import 'package:featurehub_client_api/api.dart' show FeatureState;
import 'package:featurehub_sse_client/featurehub_sse_client.dart'
    show EventSourceSubscriptionException;
import 'package:http/http.dart' show ClientException;
import 'package:openapi_dart_common/openapi.dart' show ApiException;

final _url = RegExp(r'''[A-Za-z][A-Za-z0-9+.\-]*://[^\s"'<>]*''');

final _word = RegExp(r'''[^\s"'<>]+''');

/// Whether a [word] may be a URL without a scheme, as a host given without its
/// `https://` makes: it has a query, a user or a FeatureHub path.
bool _isUrlWithoutScheme(String word) =>
    word.contains('@') ||
    word.contains('/features/') ||
    word.indexOf('?') < word.length - 1 && word.contains('?');

/// A port that is not a number, which may be a password without its `@`.
final _notAPort = RegExp(r':(?!\d*$)[^\]]*$');

/// What follows `/features/` in a FeatureHub URL is the API key.
final _afterFeatures = RegExp(r'/features/.*$');

/// [url] without its user and password, query and fragment, or anything after
/// `/features/` (an API key, in a FeatureHub URL). Of one with no scheme, which
/// is not valid, only what comes before its path.
String safeUrl(String url) {
  final scheme = url.indexOf('://');
  if (scheme < 0) {
    // (where its user and password end cannot be told)
    if (url.contains('@')) return '...';
    final end = url.indexOf(RegExp('[/?#]'));
    final host = (end < 0 ? url : url.substring(0, end)).replaceFirst(
      _notAPort,
      ':...',
    );
    return end < 0 ? host : '$host/...';
  }
  final start = scheme + 3;
  var end = url.indexOf(RegExp('[/?#]'), start);
  if (end < 0) end = url.length;
  final authority = url.substring(start, end);
  // (a password with a / or ? in it, which is not a valid URL)
  final rest = url.substring(end);
  if (!authority.contains('@') && rest.contains('@')) {
    return '${url.substring(0, start)}...';
  }
  final path = rest.split(RegExp('[?#]')).first;
  return '${url.substring(0, start)}'
      '${authority.substring(authority.lastIndexOf('@') + 1).replaceFirst(_notAPort, ':...')}'
      '${path.replaceFirst(_afterFeatures, '/features/...')}';
}

/// [text] with every URL in it made safe (see [safeUrl]).
String safeText(String text) => text.splitMapJoin(
  _url,
  onMatch: (m) => safeUrl(m[0]!),
  onNonMatch: (rest) => rest.replaceAllMapped(
    _word,
    (m) => _isUrlWithoutScheme(m[0]!) ? safeUrl(m[0]!) : m[0]!,
  ),
);

final _plainKey = RegExp(r'^[A-Za-z0-9_.\-]+$');

/// A received feature's [key] as it may be logged: a damaged answer can have
/// anything there, a URL perhaps, so only one that could be a key is given.
String safeKey(Object? key) =>
    key is String && _plainKey.hasMatch(key) ? key : '(invalid key)';

/// What may be logged of a received feature, valid or not: its key and
/// version.
String safeFeature(Object? feature) => switch (feature) {
  FeatureState(:final key, :final version) => '${safeKey(key)} v$version',
  {'key': final key, 'version': final num version} =>
    '${safeKey(key)} v$version',
  {'key': final key} => safeKey(key),
  _ => 'not a feature',
};

/// What may be logged of what a source sent.
String safeData(Object? data) => switch (data) {
  null => 'nothing',
  List() => '${data.length} features',
  _ => safeFeature(data),
};

/// [error] as text that is safe to log, or to give the application.
String safeError(Object error) => switch (error) {
  DioException(:final type, :final message, error: final cause) => [
    'DioException [${type.name}]',
    if (message != null) safeText(message),
    if (cause != null) safeError(cause),
  ].join(': '),
  // (a server's error page can repeat the request's URL)
  _SafeApiException() => '$error',
  ApiException(:final code, :final innerException) =>
    'ApiException $code'
        '${innerException == null ? '' : ': ${safeError(innerException)}'}',
  EventSourceSubscriptionException(:final statusCode) when statusCode != 0 =>
    'the server answered $statusCode',
  EventSourceSubscriptionException(:final exception?) => safeError(exception),
  ClientException(:final message) => 'ClientException: ${safeText(message)}',
  // its text can have part of the source, a URL perhaps
  FormatException(:final message) => 'FormatException: ${safeText(message)}',
  _ => safeText('$error'),
};

/// [error], or if its text is not safe to give the application, one like it
/// whose text is.
Object withSafeText(Object error) => switch (error) {
  DioException() => error.copyWith(
    message: error.message == null ? null : safeText(error.message!),
    error: switch (error.error) {
      null => null,
      final cause => withSafeText(cause),
    },
  ),
  FormatException(:final message, source: _?) => FormatException(
    safeText(message),
  ),
  _SafeApiException() => error,
  ApiException(:final code, :final innerException) => _SafeApiException(
    code,
    innerException == null ? null : safeError(innerException),
  ),
  _ => safeText('$error') == '$error' ? error : _SafeError(safeError(error)),
};

/// Runs [request], whose errors are given to the application (see
/// [withSafeText]).
Future<T> withSafeErrors<T>(Future<T> Function() request) async {
  try {
    return await request();
  } catch (e, s) {
    Error.throwWithStackTrace(withSafeText(e), s);
  }
}

class _SafeApiException extends ApiException {
  _SafeApiException(super.code, super.message);
}

class _SafeError implements Exception {
  final String message;

  const _SafeError(this.message);

  @override
  String toString() => message;
}
