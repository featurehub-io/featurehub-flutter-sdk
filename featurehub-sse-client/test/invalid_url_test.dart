// The errors for a URL that is not valid do not have it, as it can have a key
// (featurehub-protocol.yaml featurehub_edge.request_url.in_logs).
@TestOn('vm')
library;

import 'dart:io';

import 'package:featurehub_sse_client/featurehub_sse_client.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  const path = 'juad/features/fwend-key?xfeaturehub=lingling';
  for (final url in [
    'edge/$path',
    '/$path',
    '//edge/$path',
    'http:/edge/$path',
    'chago:kwong-pastry@edge/$path',
    'http://[edge/$path',
    'http://edge:kwong-pastry/$path',
    'edge:kwong-pastry/$path',
    'edge:kwong-pastry',
    'http://edge:kwong-pastry',
    'http://chago:1/kwong-pastry@edge',
    'http://chago:1/kwong-pastry@edge/$path',
    'http:/chago:kwong-pastry@edge',
    'http:chago:kwong-pastry@edge',
    'http:edge:kwong-pastry',
    'http://edge:1/kwong-pastry?x@edge',
    'http://edge:1/kwong-pastry#x@edge',
    'http://edge:1/kwong-pastry%40edge',
    'http://kwong-pastry%40edge',
    'http://kwong-pastry%40edge/$path',
    'http://kwong-pastry%2Fx/$path',
    'http://Kwong-Pastry%C3%A9/$path',
    'http://kwong-pastry%25x/$path',
    'http:/kwong-pastry%41/$path',
    'http:///kwong-pastry%61x/$path',
    'https:///ling@kwong-pastry%C3%A9',
    r'http:/\kwong-pastry%61x/',
    r'http:\/kwong-pastry%61x/',
    'http:kwong-pastry%61x/',
    'http:/kwong-pastry%61x/',
    r'http://\/kwong-pastry%61x/',
    'Kwong-Pastry%C3%A9',
    'kwong-pastry%40edge',
    'edge://kwong-pastry/$path',
    'edge://kwong-pastry',
    '//kwong-pastry/$path',
    '//kwong-pastry',
    'http:/edge:kwong-pastry',
    'ftp://chago:kwong-pastry@edge/$path',
  ]) {
    for (final onListen in [true, false]) {
      test('$url${onListen ? ', opened on listening' : ''}', () async {
        Object? error;
        try {
          final events = await EventSource.connect(
            url,
            openOnlyOnFirstListener: onListen,
            reconnectPolicy: const ReconnectPolicy(maxAttempts: 0),
          );
          await events.first;
        } catch (e) {
          error = e;
        }
        expect(error, isNotNull);
        final source = error is FormatException ? error.source : null;
        for (final secret in ['fwend-key', 'lingling', 'kwong-pastry']) {
          expect('$error $source'.toLowerCase(), isNot(contains(secret)));
        }
      });
    }
  }

  // featurehub_edge.request_url.host_name_escapes
  for (final (host, port) in [
    ('kwong%2Dpastry', ''),
    ('kwong%41pastry', ''),
    ('x@kwong%C3%A9', ''),
    ('kwong%41pastry', ':8080'),
    ('x:y@kwong%41pastry', ':8080'),
  ]) {
    for (final onListen in [true, false]) {
      test(
        '$host$port is not looked up${onListen ? ', on listening' : ''}',
        () async {
          final asked = <Object?>[];
          await IOOverrides.runZoned(
            () async {
              await expectLater(() async {
                final events = await EventSource.connect(
                  'http://$host.invalid$port/$path',
                  openOnlyOnFirstListener: onListen,
                  reconnectPolicy: const ReconnectPolicy(maxAttempts: 0),
                );
                await events.first;
              }(), throwsFormatException);
            },
            socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) {
              asked.add(host);
              throw const SocketException('fiona');
            },
          );
          expect(asked, isEmpty);
        },
      );
    }
  }

  test('an application\'s error with a quote in its URL is not quoted', () async {
    for (final quote in ['"', "'", '<']) {
      Object? error;
      try {
        await EventSource.connect(
          'http://edge/x',
          client: MockClient(
            (_) => throw StateError(
              'no answer from http://edge/x?a=${quote}isaan$quote&token=lingling',
            ),
          ),
        );
      } catch (e) {
        error = e;
      }
      expect('$error', contains('edge'));
      expect('$error', isNot(contains('lingling')));
      expect('$error', isNot(contains('isaan')));
    }
  });

  test('a Uri with an escaped host is refused too', () {
    expect(
      EventSource.connect(Uri.parse('http://kwong%2Fpastry.invalid/$path')),
      throwsFormatException,
    );
  });
}
