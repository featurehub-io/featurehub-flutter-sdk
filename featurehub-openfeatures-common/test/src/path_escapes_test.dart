// A host's path is sent byte for byte, escapes included (featurehub-protocol.yaml
// conformance request-urls.path-escapes).
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

void main() {
  test("the host's path escapes are sent as given", () async {
    // (the request line as received: HttpServer would parse it)
    final targets = <String>[];
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) {
      socket.listen((data) {
        targets.add(latin1.decode(data).split(' ')[1]);
        socket.write(
          'HTTP/1.1 503 No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
        );
        socket.flush().then((_) => socket.close()).ignore();
      }, onError: (_) {});
    });
    final host = 'http://127.0.0.1:${server.port}/a%7eb%7E%2d';
    for (final mode in [
      FeatureHubUpdateMode.streaming,
      FeatureHubUpdateMode.activePolling,
    ]) {
      final connection = FeatureHubConnection(
        host: host,
        apiKey: 'default/env/key',
        mode: mode,
      );
      await connection.startAndWait(const Duration(milliseconds: 200));
      await connection.close();
    }
    final updater = FeatureHubFeatureUpdater(host: host, apiKey: 'env/key');
    await updater.update('tofu', FeatureUpdate.lock(true));
    updater.close();
    expect(targets, hasLength(3));
    expect(targets, everyElement(startsWith('/a%7eb%7E%2d/features')));
  });
}
