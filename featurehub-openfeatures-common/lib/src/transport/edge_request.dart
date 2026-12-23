import 'dart:convert';

import 'package:crypto/crypto.dart';

/// The protocol generation this SDK speaks to FeatureHub Edge, sent as the
/// `sdk_version` query parameter on every poll and streaming connection.
///
/// It is not this package's version: it changes only when the wire protocol
/// changes. Generation 2 is what lets Edge hold a quiet streaming connection
/// for a `Last-Event-ID` that is current, rather than send the features
/// again.
const edgeSdkVersion = 2;

/// The query parameters the SDK sends itself. A host's own query string
/// does not repeat them: each is sent once, in its place.
const _sdkParameters = {'apiKey', 'contextSha', 'sdk_version', 'xfeaturehub'};

/// The `contextSha` query parameter for [xFeatureHubHeader]: its sha256, or
/// `0` when there is none (a client-evaluated key, or no attributes).
///
/// Edge does not read it: it keeps a cache in front of Edge from serving
/// one context's features for another, as the `x-featurehub` header is not
/// part of a cache key.
String contextShaOf(String? xFeatureHubHeader) =>
    xFeatureHubHeader == null || xFeatureHubHeader.isEmpty
    ? '0'
    : sha256.convert(utf8.encode(xFeatureHubHeader)).toString();

/// The SDK's own protocol headers, which an extra header never replaces:
/// the context, the polling ETag and the streaming last event id.
const _protocolHeaders = {'x-featurehub', 'if-none-match', 'last-event-id'};

/// [headers] (an application's extra headers) without any named as one of
/// the SDK's protocol headers, in any case: `x-featurehub`, `If-None-Match`
/// and `Last-Event-ID` are never sent from them, whether or not the SDK
/// sends its own (featurehub-protocol.yaml featurehub_edge.extra_headers).
Map<String, String> withoutProtocolHeaders(Map<String, String> headers) => {
  for (final MapEntry(:key, :value) in headers.entries)
    if (!_protocolHeaders.contains(key.toLowerCase())) key: value,
};

/// A FeatureHub Edge host split into its URL without a query string
/// ([base]) and the query string it carried ([query]), less any parameters
/// the SDK sends itself.
class EdgeHost {
  /// The host without its query string, or a `/` at its end.
  final String base;

  /// The host's own query string, sent as it is (not decoded and encoded
  /// again) before the SDK's parameters. Empty if it has none.
  final String query;

  EdgeHost._(String base, this.query)
    : base = base.replaceFirst(RegExp(r'/+$'), '');

  /// Splits [host].
  factory EdgeHost(String host) {
    final at = host.indexOf('?');
    if (at < 0) return EdgeHost._(host, '');
    final query = host
        .substring(at + 1)
        .split('&')
        .where((p) => p.isNotEmpty && !_sdkParameters.contains(_nameOf(p)));
    return EdgeHost._(host.substring(0, at), query.join('&'));
  }

  /// The name of a query [parameter], decoded if it can be.
  static String _nameOf(String parameter) {
    final name = parameter.split('=').first;
    try {
      return Uri.decodeQueryComponent(name);
    } on ArgumentError {
      return name;
    }
  }

  /// The streaming URL for [apiKey]:
  /// `<host>/features/<key>?contextSha=<sha>&sdk_version=2`, after the host's
  /// own parameters, with `xfeaturehub` last when [xfeaturehub] is given
  /// (a browser, which cannot send the `x-featurehub` header).
  ///
  /// [xFeatureHubHeader] is the context for a server-evaluated key (null for
  /// a client-evaluated one): it gives the `contextSha`.
  String streamUrl(
    String apiKey, {
    String? xFeatureHubHeader,
    bool xfeaturehub = false,
  }) {
    final params = [
      MapEntry('contextSha', contextShaOf(xFeatureHubHeader)),
      MapEntry('sdk_version', '$edgeSdkVersion'),
      if (xfeaturehub && xFeatureHubHeader != null)
        MapEntry('xfeaturehub', xFeatureHubHeader),
    ];
    final encoded = params
        .map(
          (p) =>
              '${Uri.encodeQueryComponent(p.key)}='
              '${Uri.encodeQueryComponent(p.value)}',
        )
        .join('&');
    return '$base/features/$apiKey?${query.isEmpty ? '' : '$query&'}$encoded';
  }
}

/// [text] (a URL, or an error naming one) with [apiKey] left out, for the
/// logs: anyone holding the key can read the environment's features.
String withoutApiKey(String text, String apiKey) => apiKey.isEmpty
    ? text
    : text
          .replaceAll(apiKey, '<API key>')
          .replaceAll(Uri.encodeFull(apiKey), '<API key>')
          .replaceAll(Uri.encodeComponent(apiKey), '<API key>');
