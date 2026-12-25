// featurehub-protocol.yaml 1.13.0 providers.context_change.invalid_context and
// same_context_again (conformance invalid-context, same-context-repeated)
import 'dart:async';

import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_client_sdk/featurehub_openfeatures_client_sdk.dart';
import 'package:openfeature_dart_client_sdk/openfeature_dart_client_sdk.dart';
import 'package:test/test.dart';

import 'support.dart';

final _invalid = EvaluationContext(
  attributes: {
    'nested': {'a': 1},
  },
);
EvaluationContext _at(String shop) =>
    EvaluationContext(attributes: {'shop': shop});

void main() {
  late FeatureHubProvider provider;
  late FakeTransport transport;
  late List<Object> events;
  late int connections;

  void create({
    Duration waitForReady = const Duration(milliseconds: 100),
    bool fail = false,
    Future<void>? hold,
  }) {
    connections = 0;
    events = [];
    provider = FeatureHubProvider(
      waitForReady: waitForReady,
      transportFactory: (target) {
        connections++;
        return transport = FakeTransport(target.repository, bundle, fail: fail)
          ..hold = hold;
      },
    );
    final sub = provider.events.listen(
      (e) =>
          events.add(e.type == ProviderEventType.error ? e.errorCode! : e.type),
    );
    addTearDown(sub.cancel);
    addTearDown(provider.shutdown);
  }

  Future<void> change(EvaluationContext context) =>
      provider.onContextChanged(EvaluationContext.empty, context);

  ResolutionDetails<String> who() =>
      provider.resolveStringValue('who', 'tofu', EvaluationContext.empty);

  Future<void> expectInvalid() async {
    expect(who().value, 'tofu');
    expect(who().errorCode, ErrorCode.invalidContext);
  }

  Future<void> started({Duration? waitForReady}) async {
    create(waitForReady: waitForReady ?? const Duration(milliseconds: 100));
    await provider.initialize(_at('pastry'));
    events.clear();
  }

  test('an invalid context is an error until a valid one; the context kept '
      'needs no request', () async {
    await started();
    await change(_invalid);
    expect(events, [ErrorCode.invalidContext]);
    await expectInvalid();
    expect(transport.headers, ['shop=pastry']);

    await change(_at('pastry'));
    expect(events.last, ProviderEventType.contextChanged);
    expect(who().value, 'pastry');
    expect(transport.headers, ['shop=pastry']);
  });

  for (final inTime in [true, false]) {
    test('while a change is pending: its end is not reported, its features '
        'having ${inTime ? 'arrived' : 'timed out'}', () async {
      await started();
      final arrived = Completer<void>();
      transport.hold = arrived.future;
      final chicken = change(_at('chicken'));
      await change(_invalid);
      expect(events, [ProviderEventType.reconciling, ErrorCode.invalidContext]);
      if (inTime) arrived.complete();
      await chicken;
      if (!inTime) arrived.complete();
      await pumpEventQueue();
      expect(events, hasLength(2));
      await expectInvalid();

      // chicken's features are held: nothing is fetched
      await change(_at('chicken'));
      expect(events.last, ProviderEventType.contextChanged);
      expect(who().value, 'chicken');
      expect(transport.headers, ['shop=pastry', 'shop=chicken']);
    });
  }

  test('after a change that timed out, features that arrive later are not '
      'announced', () async {
    await started();
    final arrived = Completer<void>();
    transport.hold = arrived.future;
    await change(_at('chicken'));
    await change(_invalid);
    events.clear();
    arrived.complete();
    await pumpEventQueue();
    expect(events, isEmpty);
  });

  test('a rejection while it is invalid is reported as stale once a valid '
      'context has been given', () async {
    await started();
    await change(_invalid);
    provider.repository!.notify(SSEResultState.failure, null);
    await pumpEventQueue();
    expect(events, [ErrorCode.invalidContext]);
    await change(_at('pastry'));
    expect(events.sublist(1), [
      ProviderEventType.contextChanged,
      ProviderEventType.stale,
    ]);
    expect(who().value, 'pastry');
    // once
    await change(_at('pastry'));
    expect(events.last, ProviderEventType.contextChanged);
  });

  group('initialized with an invalid context,', () {
    test('it fails, starting nothing; the next valid one starts it', () async {
      create();
      await provider.initialize(_invalid);
      expect(events, [ErrorCode.invalidContext]);
      expect(connections, 0);
      await expectInvalid();
      await change(_invalid);
      expect(connections, 0);

      await change(_at('chicken'));
      expect(events.sublist(2), [
        ProviderEventType.ready,
        ProviderEventType.contextChanged,
      ]);
      expect(who().value, 'chicken');
      expect(transport.headers, ['shop=chicken']);
    });

    test('a rejection of the next valid one is fatal', () async {
      create(fail: true);
      await provider.initialize(_invalid);
      await change(_at('chicken'));
      expect(events, [ErrorCode.invalidContext, ErrorCode.providerFatal]);
    });

    test('through the OpenFeature API', () async {
      final api = OpenFeatureAPI.instance;
      addTearDown(api.shutdown);
      await api.setEvaluationContextAndWait(_at('pastry'));
      create();
      await api.setProviderAndWait(provider);
      await expectLater(
        api.setEvaluationContextAndWait(_invalid),
        throwsA(isA<OpenFeatureException>()),
      );
      expect(
        api.getClient().getStringDetails('who', 'tofu').errorCode,
        ErrorCode.invalidContext,
      );
      await api.setEvaluationContextAndWait(_at('chicken'));
      expect(api.getClient().getStringValue('who', 'tofu'), 'chicken');
    });
  });

  for (final inTime in [true, false]) {
    test('given while it is initializing, READY and running out of time are '
        'not reported (features ${inTime ? 'in time' : 'late'})', () async {
      final arrived = Completer<void>();
      create(hold: arrived.future);
      final initialized = provider.initialize(_at('chicken'));
      await pumpEventQueue();
      await change(_invalid);
      if (inTime) arrived.complete();
      await initialized;
      if (!inTime) arrived.complete();
      await pumpEventQueue();
      expect(events, [ErrorCode.invalidContext]);
      await expectInvalid();
      await change(_at('chicken'));
      expect(events.last, ProviderEventType.contextChanged);
      expect(who().value, 'chicken');
      expect(transport.headers, ['shop=chicken']);
    });
  }

  test('a rejection before any features is fatal, though the context is '
      'invalid', () async {
    create(hold: Completer<void>().future);
    final initialized = provider.initialize(_at('chicken'));
    await pumpEventQueue();
    await change(_invalid);
    provider.repository!.notify(SSEResultState.failure, null);
    await initialized;
    expect(events, [ErrorCode.invalidContext, ErrorCode.providerFatal]);
  });

  test('the same change repeated waits only for what is left of the first '
      'one\'s time; after it, for all of it again', () async {
    const wait = Duration(milliseconds: 600);
    await started(waitForReady: wait);
    transport.hold = Completer<void>().future;
    final watch = Stopwatch()..start();
    final first = change(_at('chicken')).then((_) => watch.elapsedMilliseconds);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final second = change(
      _at('chicken'),
    ).then((_) => watch.elapsedMilliseconds);
    for (final ended in await Future.wait([first, second])) {
      expect(ended, inInclusiveRange(590, 850));
    }
    expect(transport.headers, hasLength(2));

    watch.reset();
    await change(_at('chicken'));
    expect(watch.elapsedMilliseconds, inInclusiveRange(590, 850));
    expect(transport.headers, hasLength(2));
  });
}
