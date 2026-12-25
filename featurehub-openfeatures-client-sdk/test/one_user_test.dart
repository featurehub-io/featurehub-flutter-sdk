// A server-evaluated key is for one user: another's context is refused
// (featurehub-protocol.yaml providers.context_change.single_context.one_user).
import 'dart:async';

import 'package:featurehub_openfeatures_client_sdk/featurehub_openfeatures_client_sdk.dart';
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';
import 'package:test/test.dart';

import 'support.dart';

EvaluationContext _context(String? user, String shop) =>
    EvaluationContext(targetingKey: user, attributes: {'shop': shop});

void main() {
  late FeatureHubProvider provider;
  late FakeTransport transport;
  late List<ProviderEvent> events;

  void create({bool sendContext = true, Future<void>? hold}) {
    events = [];
    provider = FeatureHubProvider(
      sendContext: sendContext,
      transportFactory: (target) =>
          transport = FakeTransport(target.repository, bundle)..hold = hold,
    );
    final sub = provider.events.listen(events.add);
    addTearDown(sub.cancel);
    addTearDown(provider.shutdown);
  }

  Future<void> change(EvaluationContext context) async {
    await provider.onContextChanged(EvaluationContext.empty, context);
    await pumpEventQueue();
  }

  ResolutionDetails<String> who() =>
      provider.resolveStringValue('who', 'tofu', EvaluationContext.empty);

  for (final (name, first, other) in [
    ('another user', 'ling', 'orm'),
    ('a sign-in', null, 'ling'),
    ('a sign-out', 'ling', null),
  ]) {
    test('$name is refused until the context is the first\'s again', () async {
      create();
      await provider.initialize(_context(first, 'pastry'));
      await pumpEventQueue();
      expect(who().value, 'pastry');
      final sent = transport.headers.length;
      events.clear();

      await change(_context(other, 'chicken'));
      expect(events.single.type, ProviderEventType.error);
      expect(events.single.errorCode, ErrorCode.invalidContext);
      expect(events.single.message, contains('create a new one'));
      expect(who().value, 'tofu', reason: 'no features for them');
      expect(who().errorCode, ErrorCode.invalidContext);
      expect(transport.headers, hasLength(sent), reason: 'none sent');

      // initializing again does not get round it
      await provider.initialize(_context(other, 'chicken'));
      expect(who().errorCode, ErrorCode.invalidContext);
      expect(transport.headers, hasLength(sent), reason: 'none sent');

      await change(_context(first, 'pastry'));
      expect(who().value, 'pastry');
      // their own attributes may change
      await change(_context(first, 'chicken'));
      expect(who().value, 'chicken');
    });
  }

  for (final (name, give)
      in <(String, Future<void> Function(EvaluationContext))>[
        (
          'changed',
          (c) => provider.onContextChanged(EvaluationContext.empty, c),
        ),
        ('initialized again', (c) => provider.initialize(c)),
      ]) {
    test('$name while initializing: another user is refused', () async {
      final arrived = Completer<void>();
      create(hold: arrived.future);
      final first = provider.initialize(_context('ling', 'pastry'));
      await pumpEventQueue();
      final second = give(_context('orm', 'chicken'));
      arrived.complete();
      await Future.wait([first, second]);
      await pumpEventQueue();
      expect(events.map((e) => e.errorCode), [ErrorCode.invalidContext]);
      expect(who().errorCode, ErrorCode.invalidContext);
      expect(transport.headers.join(), isNot(contains('orm')));
    });
  }

  test('with features evaluated locally, any number of users', () async {
    create(sendContext: false);
    await provider.initialize(_context('ling', 'pastry'));
    await change(_context('orm', 'chicken'));
    expect(who().errorCode, isNull);
  });
}
