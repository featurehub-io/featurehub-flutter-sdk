// featurehub-protocol.yaml last_event_id.unreadable_events, and
// repository.update_rule_new_context.until_then
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:featurehub_sse_client/featurehub_sse_client.dart';
import 'package:test/test.dart';

String _event(String name, String id, String data) =>
    'event: $name\nid: $id\ndata: $data\n\n';

String _feature(int version) => jsonEncode({
  'id': 'k',
  'key': 'keep-silent',
  'version': version,
  'type': 'STRING',
  'value': 'v$version',
});

void main() {
  for (final (name, event) in [
    ('a single feature', _event('feature', '5', _feature(5))),
    ('a delete', _event('delete_feature', '5', '{"key":"keep-silent"}')),
    ('an ack', _event('ack', '5', '{}')),
  ]) {
    test('a connection for a changed context, lost after $name and before its '
        'full set, is made again with no Last-Event-ID', () async {
      final requests = <(String?, String?)>[];
      final third = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        requests.add((
          request.headers.value('x-featurehub'),
          request.headers.value('last-event-id'),
        ));
        final connection = requests.length;
        final response = request.response
          ..bufferOutput = false
          ..headers.contentType = ContentType('text', 'event-stream');
        response.write(
          connection == 2
              ? event
              : _event('features', '1', '[${_feature(connection)}]'),
        );
        await response.flush();
        if (connection == 2) await response.close();
        if (connection == 3) third.complete();
      });
      final connection = FeatureHubConnection(
        host: 'http://127.0.0.1:${server.port}',
        apiKey: 'env/key',
        reconnectPolicy: const ReconnectPolicy(
          delay: Duration(milliseconds: 100),
        ),
      );
      const wait = Duration(seconds: 5);
      await connection.startAndWait(
        wait,
        context: mapEvaluationContext({'plan': 'basic'}),
      );
      final changed = connection.setContext(
        mapEvaluationContext({'plan': 'premium'}),
        wait,
      );
      await third.future.timeout(wait);
      expect(await changed, Readyness.Ready);
      expect(requests, [
        ('plan=basic', null),
        ('plan=premium', null),
        ('plan=premium', null),
      ]);
      expect(connection.repository.getString('keep-silent'), 'v3');
      await connection.close();
      await server.close(force: true);
    });
  }

  /// The Last-Event-ID of each connection when the first sends a full set,
  /// [second], and a good update, the next a full set, and the third stays
  /// open.
  Future<(List<String?>, String?)> connections(String second) async {
    final ids = <String?>[];
    final third = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      ids.add(request.headers.value('last-event-id'));
      final connection = ids.length;
      final response = request.response
        ..bufferOutput = false
        ..headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
      response.write(switch (connection) {
        1 =>
          '${_event('features', '1', '[${_feature(1)}]')}$second'
              '${_event('feature', '3', _feature(3))}',
        2 => _event('features', '9', '[${_feature(4)}]'),
        _ => ': waiting\n\n',
      });
      await response.flush();
      if (connection == 3) {
        third.complete();
      } else {
        await response.close();
      }
    });
    final repo = ClientFeatureRepository();
    final listener = EventSourceRepositoryListener(
      'http://127.0.0.1:${server.port}',
      'env/key*1',
      repo,
      reconnectPolicy: const ReconnectPolicy(
        delay: Duration(milliseconds: 100),
      ),
    );
    await third.future.timeout(const Duration(seconds: 5));
    final value = repo.getString('keep-silent');
    listener.close();
    await server.close(force: true);
    return (ids, value);
  }

  for (final (name, event) in [
    ('a feature cut off', _event('feature', '2', '{"id":')),
    ('features cut off', _event('features', '2', '[{"id":')),
    ('a deletion cut off', _event('delete_feature', '2', '{"key":')),
    ('a feature with empty data', 'event: feature\nid: 2\ndata:\n\n'),
    ('features that are not a list', _event('features', '2', '{}')),
    ('a feature that is not an object', _event('feature', '2', '["ling"]')),
  ]) {
    test('after $name, the reconnection gets every feature', () async {
      final (ids, value) = await connections(event);
      expect(ids, [null, null, '9']);
      expect(value, 'v4');
    });
  }

  for (final (name, event) in [
    ('an unreadable ack', _event('ack', '2', '{"id":')),
    (
      'a feature with no version',
      _event('feature', '2', '{"id":"k","key":"keep-silent"}'),
    ),
    ('a heartbeat', _event('ack', '2', '"❤️"')),
    ('a good feature', _event('feature', '2', _feature(2))),
  ]) {
    test('after $name, it sends the last id', () async {
      final (ids, value) = await connections(event);
      expect(ids, [null, '3', '9']);
      expect(value, 'v4');
    });
  }
}
