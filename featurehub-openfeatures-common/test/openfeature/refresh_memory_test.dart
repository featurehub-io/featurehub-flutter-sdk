// Reading flags must not keep anything for the life of the connection.
@TestOn('vm')
library;

import 'dart:async';

import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

class _Transport implements FeatureHubTransport {
  Future<void> Function() refresh = () async {};

  @override
  Future<void> start() async {}

  @override
  Future<void> contextChanged() async {}

  @override
  Future<void> refreshIfStale() => refresh();

  @override
  Future<void> close() async {}
}

/// Refreshes, and gives a weak reference to what the transport's future held.
/// (On its own, so that nothing of it stays on the test's stack.)
Future<WeakReference<Object>> _refresh(
  FeatureHubConnection connection,
  _Transport transport,
) async {
  final pastry = List.filled(100, 'kwong pastry');
  transport.refresh = () => Future<Object>.value(pastry);
  await connection.refreshIfStale();
  transport.refresh = () async {};
  return WeakReference(pastry);
}

void main() {
  late _Transport transport;
  late FeatureHubConnection connection;

  setUp(() {
    transport = _Transport();
    connection = FeatureHubConnection(transport: transport);
    addTearDown(connection.close);
  });

  test('a refresh that is over is not kept', () async {
    final kept = await _refresh(connection, transport);
    // (allocating makes the garbage collector run)
    final watch = Stopwatch()..start();
    while (kept.target != null && watch.elapsed < const Duration(seconds: 5)) {
      List.generate(1000, (i) => List.filled(1000, i));
      await Future<void>.delayed(Duration.zero);
    }
    expect(kept.target, isNull);
  });

  test('closing ends the wait for one', () async {
    final never = Completer<void>();
    transport.refresh = () => never.future;
    final waiting = [connection.refreshIfStale(), connection.refreshIfStale()];
    await connection.close();
    await Future.wait(waiting).timeout(const Duration(seconds: 1));
    await connection.refreshIfStale().timeout(const Duration(seconds: 1));
    // an error after that is nobody's
    never.completeError(StateError('late'));
    await pumpEventQueue();
  });

  test('an error of the transport is given to the caller', () async {
    transport.refresh = () async => throw StateError('chago');
    await expectLater(connection.refreshIfStale(), throwsStateError);
  });
}
