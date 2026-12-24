// A server-evaluated key is for one user: another's context is refused
// (featurehub-protocol.yaml providers.context_change.single_context.one_user).
import 'package:featurehub_client_api/api.dart';
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

const _wait = Duration(seconds: 1);
final _refused = throwsA(isA<AnotherUserException>());

MappedContext _user(String? user, {String plan = 'basic'}) =>
    mapEvaluationContext({'targetingKey': user, 'plan': plan});

class _Transport implements FeatureHubTransport {
  final FeatureHubTransportTarget target;
  final headers = <String?>[];
  _Transport(this.target);

  void _send() {
    headers.add(target.contextHeader);
    target.repository.notify(SSEResultState.features, <FeatureState>[]);
  }

  @override
  Future<void> start() async => _send();
  @override
  Future<void> contextChanged() async => _send();
  @override
  Future<void> refreshIfStale() async {}
  @override
  Future<void> close() async {}
}

void main() {
  late _Transport transport;
  FeatureHubConnection connect({bool sendContext = true}) {
    final connection = FeatureHubConnection(
      sendContext: sendContext,
      transportFactory: (target) => transport = _Transport(target),
    );
    addTearDown(connection.close);
    return connection;
  }

  for (final (name, first, other) in [
    ('another user', 'ling', 'orm'),
    ('a sign-in', null, 'ling'),
    ('a sign-out', 'ling', null),
  ]) {
    test('a connection refuses $name, and stays as it was', () async {
      final connection = connect();
      await connection.startAndWait(_wait, context: _user(first));
      final header = _user(first).header;
      await expectLater(connection.setContext(_user(other), _wait), _refused);
      expect(connection.repository.readyness, Readyness.Ready);
      expect(connection.contextChangePending, false);
      expect(connection.repository.clientContext.generateHeader(), header);
      expect(transport.headers, [header]);

      // the user's own attributes may change
      final premium = _user(first, plan: 'premium');
      expect(await connection.setContext(premium, _wait), Readyness.Ready);
      expect(transport.headers, [header, premium.header]);
    });
  }

  test('a connection started for another user than setContext\'s is '
      'refused', () async {
    final connection = connect();
    await connection.setContext(_user('ling'), _wait);
    await expectLater(connection.start(context: _user('orm')), _refused);
    await connection.start(context: _user('ling'));
  });

  test('a first context that is not anyone\'s yet does not say who the user '
      'is', () async {
    final connection = connect();
    await connection.start(context: _user(null), userKnown: false);
    await connection.setContext(_user('ling'), _wait);
    await expectLater(connection.setContext(_user('orm'), _wait), _refused);
  });

  test('an empty user key is no user key', () async {
    final connection = connect();
    await connection.start(context: _user(null));
    await connection.setContext(_user('', plan: 'premium'), _wait);
    await expectLater(connection.setContext(_user('ling'), _wait), _refused);
  });

  test('with features evaluated locally, any number of users', () async {
    final connection = connect(sendContext: false);
    await connection.start(context: _user('ling'));
    await connection.setContext(_user('orm'), _wait);
    connection.repository.clientContext
      ..userKey('ling').build()
      ..userKey('orm').build();
  });

  for (final (name, create)
      in <(String, void Function(ClientFeatureRepository))>[
        (
          'polling',
          (r) => FeatureHubRestClient('http://localhost', ['e/k'], r),
        ),
        (
          'your own server',
          (r) => FeatureSnapshotClient('http://localhost', r),
        ),
        (
          'streaming',
          (r) => EventSourceRepositoryListener(
            'http://localhost',
            'e/k',
            r,
            doInit: false,
          ),
        ),
      ]) {
    test('$name, used directly: building another user\'s context throws, and '
        'the context stays as it was', () {
      final repository = ClientFeatureRepository();
      addTearDown(repository.shutdown);
      final context = repository.clientContext..userKey('ling');
      create(repository);
      context.attr('plan', 'premium').build();
      final header = context.generateHeader();
      for (final change in [
        () => context.userKey('orm').build(),
        () => context.clear().build(),
      ]) {
        expect(change, _refused);
        expect(context.generateHeader(), header);
      }
    });
  }

  test('built directly with no user key, the user is anonymous: a sign-in is '
      'refused', () {
    final repository = ClientFeatureRepository();
    addTearDown(repository.shutdown);
    final context = repository.clientContext;
    FeatureHubRestClient('http://localhost', ['e/k'], repository);
    context.attr('plan', 'basic').build();
    expect(() => context.userKey('ling').build(), _refused);
    expect(context.generateHeader(), 'plan=basic');
    context.attr('plan', 'premium').build();
  });

  for (final mode in FeatureHubUpdateMode.values) {
    test('connecting before anyone is known does not make the user anonymous '
        '(${mode.name})', () async {
      final connection = FeatureHubConnection(
        host: 'http://localhost:1',
        apiKey: 'e/k',
        mode: mode,
      );
      addTearDown(connection.close);
      final context = _user(null);
      await connection.startAndWait(
        const Duration(milliseconds: 200),
        context: context,
        userKnown: false,
      );
      const limit = Duration(milliseconds: 50);
      await connection.setContext(_user('ling'), limit);
      await expectLater(connection.setContext(_user('orm'), limit), _refused);
    });
  }

  test('the error does not say who the users are', () {
    expect('${AnotherUserException()}', contains('create a new one'));
  });
}
