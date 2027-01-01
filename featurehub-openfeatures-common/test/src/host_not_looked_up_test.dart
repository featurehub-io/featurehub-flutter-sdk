// A host name with a % in it, most likely a mistyped password, is not looked up
// (featurehub-protocol.yaml featurehub_edge.request_url.host_name_escapes).
@TestOn('vm')
library;

import 'dart:io';

import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

void main() {
  group('nothing connects to, or looks up,', () {
    for (final host in ['kwong%2Dpastry', 'kwong%41pastry', 'kwong%2Fpastry']) {
      for (final (how, mode) in [
        ('host', FeatureHubUpdateMode.streaming),
        ('host', FeatureHubUpdateMode.activePolling),
        ('host', FeatureHubUpdateMode.passivePolling),
        ('featuresUrl', FeatureHubUpdateMode.activePolling),
      ]) {
        test('$host as a $how, ${mode.name}', () async {
          final asked = <Object?>[];
          await IOOverrides.runZoned(
            () async {
              final repo = ClientFeatureRepository();
              addTearDown(repo.shutdown);
              final url = 'http://$host.invalid/juad';
              try {
                final connection = FeatureHubConnection(
                  host: how == 'host' ? url : null,
                  apiKey: how == 'host' ? 'default/env/key' : null,
                  featuresUrl: how == 'host' ? null : url,
                  repository: repo,
                  mode: mode,
                );
                addTearDown(connection.close);
                await connection.startAndWait(
                  const Duration(milliseconds: 200),
                );
              } on FormatException {
                // (refused as it is made)
              }
            },
            socketConnect:
                (host, port, {sourceAddress, sourcePort = 0, timeout}) {
                  asked.add(host);
                  throw const SocketException('fiona');
                },
            socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) {
              asked.add(host);
              throw const SocketException('fiona');
            },
          );
          expect(asked, isEmpty);
        });
      }
    }
  });
}
