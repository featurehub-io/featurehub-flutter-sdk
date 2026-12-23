// Reads a flag through OpenFeature with the FeatureHub provider.
//
//   FEATUREHUB_EDGE_URL=https://edge.example.com \
//   FEATUREHUB_CLIENT_API_KEY='default/<environment id>/<key>' \
//   dart run example/main.dart
//
// In a Flutter app the provider is set up the same way, typically before
// runApp. The evaluation context may change when that user's own attributes
// do. With a server-evaluated key, never use one provider for another user:
// shut it down and create a new one.
import 'dart:io';

import 'package:featurehub_openfeatures_client_sdk/featurehub_openfeatures_client_sdk.dart';
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';

Future<void> main() async {
  final host = Platform.environment['FEATUREHUB_EDGE_URL'];
  final apiKey = Platform.environment['FEATUREHUB_CLIENT_API_KEY'];
  if (host == null || apiKey == null) {
    stderr.writeln('Set FEATUREHUB_EDGE_URL and FEATUREHUB_CLIENT_API_KEY');
    exitCode = 1;
    return;
  }

  final api = OpenFeatureAPI.instance;
  await api.setEvaluationContextAndWait(
    EvaluationContext(
      targetingKey: 'user-123',
      attributes: {'country': 'new_zealand'},
    ),
  );
  await api.setProviderAndWait(FeatureHubProvider(host: host, apiKey: apiKey));

  final client = api.getClient();
  final enabled = client.getBooleanValue('new-checkout', false);
  stdout.writeln('new-checkout is ${enabled ? 'on' : 'off'}');

  await api.shutdown();
}
