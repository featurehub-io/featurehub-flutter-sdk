// A hybrid (VM-side) SSE server for the browser tests. It reports its port,
// then for each request: replies to /features/<key> with a features event and
// then a failure event if the key is "fail", and reports each request's query.
// The first request for the key "slow" is left unanswered, and a key ending
// "gone" or "broken" is answered 404 or 503 (the browser closes the stream
// either way, without saying which). Polling requests
// (GET /features?apiKey=...) are answered gzip-compressed. A key with
// "/short" in it is sent its features and a bye, and the stream closed at
// once, as a cache replaying a closed stream would. The first request for a
// key ending "/lost" is sent only an ack with an id, and closed.
import 'dart:convert';
import 'dart:io';

import 'package:stream_channel/stream_channel.dart';

Future<void> hybridMain(StreamChannel<Object?> channel) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.autoCompress = false; // polling responses are compressed by hand
  channel.sink.add(server.port);

  var slowSeen = false;
  var lostSeen = false;
  server.listen((request) async {
    if (request.uri.path.endsWith('/slow') && !slowSeen) {
      slowSeen = true;
      channel.sink.add({'path': request.uri.path, 'hung': true});
      return; // never respond
    }
    channel.sink.add({
      'path': request.uri.path,
      'query': request.uri.query,
      'xfeaturehub': request.uri.queryParameters['xfeaturehub'],
      'lastEventId': request.headers.value('last-event-id'),
    });

    final response = request.response;
    response.headers.set('Access-Control-Allow-Origin', '*');

    if (request.uri.path == '/features') {
      channel.sink.add({
        'acceptEncoding': request.headers.value('accept-encoding'),
      });
      response.headers
        ..contentType = ContentType.json
        ..set('content-encoding', 'gzip');
      response.add(
        gzip.encode(
          utf8.encode(
            jsonEncode([
              {
                'id': 'env',
                'features': [
                  {
                    'id': 'fv1',
                    'key': 'colour',
                    'version': 1,
                    'type': 'STRING',
                    'value': 'blue',
                    'l': false,
                  },
                ],
              },
            ]),
          ),
        ),
      );
      await response.close();
      return;
    }

    for (final (suffix, status) in [('/gone', 404), ('/broken', 503)]) {
      if (request.uri.path.endsWith(suffix)) {
        response.statusCode = status;
        await response.close();
        return;
      }
    }

    response.headers.contentType = ContentType('text', 'event-stream');
    response.bufferOutput = false;

    if (request.uri.path.endsWith('/lost') && !lostSeen) {
      lostSeen = true;
      response.write('retry: 10\nid: 5\nevent: ack\ndata: {}\n\n');
      await response.flush();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await response.close();
      return;
    }

    final features = [
      {
        'id': 'fv1',
        'key': 'colour',
        'version': 1,
        'type': 'STRING',
        'value': 'blue',
        'l': false,
      },
    ];
    response.write('id: 3\nevent: features\ndata: ${jsonEncode(features)}\n\n');
    await response.flush();

    if (request.uri.path.contains('/short')) {
      // reconnect quickly, if the browser is left to do it
      response.write('retry: 10\nevent: bye\ndata: {}\n\n');
      await response.close();
      return;
    }

    if (request.uri.path.endsWith('/fail')) {
      response.write('event: failure\ndata: {}\n\n');
      await response.flush();
    }
    // keep the connection open; the browser closes it
  });
}
