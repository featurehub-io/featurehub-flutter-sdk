/// What the SDK may log, or tell the application in an error or event: never
/// a URL's query, its user and password, or an API key, as they can hold the
/// user's context and tokens (featurehub-protocol.yaml
/// featurehub_edge.request_url.in_logs).
library;

import 'dart:async';

import 'package:dio/dio.dart';
import 'package:featurehub_client_api/api.dart' show FeatureState;
import 'package:featurehub_sse_client/featurehub_sse_client.dart'
    show EventSourceSubscriptionException;
import 'package:http/http.dart' show ClientException;
import 'package:openapi_dart_common/openapi.dart' show ApiException;

// (to the next space, as its query can have a quote in it)
final _url = RegExp(r'[A-Za-z][A-Za-z0-9+.\-]*://\S*');

final _word = RegExp(r'\S+');

final _quote = RegExp('''["'<>]''');

/// Whether a [word] may be a URL without a scheme, as a host given without its
/// `https://` makes: it has a query, a user, a FeatureHub path or an escaped
/// character.
bool _isUrlWithoutScheme(String word) =>
    word.contains('@') ||
    word.contains(_escape) ||
    word.contains('/features/') ||
    word.indexOf('?') < word.length - 1 && word.contains('?');

/// An escaped character, an `@` perhaps.
final _escape = RegExp('%[0-9A-Fa-f]{2}');

/// A port that is not a number, which may be a password without its `@`.
final _notAPort = RegExp(r':(?!\d*$)[^\]]*$');

/// Only the scheme, host and port of [url]: any other part can have a password
/// with a `/`, `?` or `#` in it, even once the rest of the URL has gone. Of one
/// with no scheme, which is not valid, only what comes before its path; and
/// nothing of one that is not http or https, as its host may be a password.
String safeUrl(String url) {
  final scheme = url.indexOf('://');
  // (where its user and password end cannot be told)
  if (scheme < 0 && url.contains('@')) return '...';
  if (scheme >= 0 && !_http.hasMatch(url)) return '...';
  final start = scheme < 0 ? 0 : scheme + 3;
  var end = url.indexOf(RegExp('[/?#]'), start);
  if (end < 0) end = url.length;
  final authority = url.substring(start, end);
  final host = authority
      .substring(authority.lastIndexOf('@') + 1)
      .split(_quote)
      .first;
  // (no host name has one, but an IPv6 address may: this may be a password)
  if (host.contains('%') && !host.startsWith('[')) return '...';
  return '${url.substring(0, start)}'
      '${host.replaceFirst(_notAPort, ':...')}'
      '${end < url.length ? '/...' : ''}';
}

final _http = RegExp('^https?://', caseSensitive: false);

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
  // (a caller may catch it)
  TimeoutException(:final message?, :final duration) => TimeoutException(
    safeText(message),
    duration,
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
