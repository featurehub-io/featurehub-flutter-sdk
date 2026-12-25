// A context with no attributes at all is an anonymous user's
// (featurehub-protocol.yaml providers.context_change.single_context
// one_user_enforced.no_attributes; conformance another-user-refused).
import 'package:featurehub_openfeatures_common/featurehub_openfeatures_common.dart';
import 'package:test/test.dart';

void main() {
  test('a context built with no attributes is anonymous: signing in afterwards '
      'is refused', () {
    final repository = ClientFeatureRepository();
    addTearDown(repository.shutdown);
    final context = repository.clientContext..restrictToOneUser();
    context.build();
    expect(
      () => context.userKey('ling').build(),
      throwsA(isA<AnotherUserException>()),
    );
  });
}
