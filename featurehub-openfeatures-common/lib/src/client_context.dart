import 'package:featurehub_client_api/api.dart';

import 'openfeature/context_mapper.dart' show AnotherUserException;

import 'strategy/strategy_context.dart';

typedef ClientContextChangedHandler = Future<void> Function(String? header);

/// The context features are evaluated for: sent to the server for
/// server-evaluated API keys, and used to apply rollout strategies locally for
/// client-evaluated API keys.
class ClientContext implements StrategyContext {
  final Map<String, List<String>> _attributes = <String, List<String>>{};
  final _handlers = <ClientContextChangedHandler>[];
  int _builds = 0;
  String? _built;
  int _changes = 0;

  /// How many times [build] has found the context changed. What was asked for
  /// at an earlier count is for an earlier context, even if the context has
  /// changed back since and [generateHeader] is the same.
  int get changes => _changes;

  bool _oneUser = false;
  bool _userKnown = false;
  String? _user;

  /// The attributes last built, to go back to if [build] refuses a user.
  Map<String, List<String>> _accepted = const {};

  String? get _userkey => _attributes['userkey']?.join(',');

  /// Allows one user only, from now on: for features FeatureHub evaluates for
  /// the context it is sent (a server-evaluated key), which must never be used
  /// for more than one user. The first context built says who the user is (with
  /// no user key, an anonymous one), and
  /// [build] then throws an [AnotherUserException] for any other, or for none.
  /// The user's other attributes may change.
  void restrictToOneUser() {
    if (_oneUser) return;
    _oneUser = true;
    _accepted = Map.of(_attributes);
    if (_userkey case final userkey?) checkUser(userkey);
  }

  /// Throws an [AnotherUserException] if this is restricted to one user
  /// ([restrictToOneUser]), and [userkey] is not theirs. The first one given is,
  /// null or empty (an anonymous user) included, unless [userKnown] is false:
  /// then no user key does not say yet who the user is.
  void checkUser(String? userkey, {bool userKnown = true}) {
    if (!_oneUser) return;
    if (userkey == '') userkey = null;
    if (!userKnown && !_userKnown && userkey == null) return;
    if (_userKnown && userkey != _user) throw AnotherUserException();
    _userKnown = true;
    _user = userkey;
  }

  /// Whether this is restricted to one user ([restrictToOneUser]), and a
  /// context has said who that is.
  bool get userKnown => _userKnown;

  /// Whether that user ([userKnown]) is anonymous: they have no user key.
  bool get anonymous => _userKnown && _user == null;

  /// Is for the same one user as [other], if that is known ([userKnown]).
  /// Throws an [AnotherUserException] if this is another user's already.
  void sameUserAs(ClientContext other) {
    if (other._userKnown) checkUser(other._user);
  }

  /// Allows to set User Key context when using rollout strategy with User Key rule.
  /// userKey can be anything that identifies your user, e.g userId, email, etc.
  /// @param userKey
  /// returns [ClientContext]
  ClientContext userKey(String userkey) {
    _attributes['userkey'] = [userkey];
    return this;
  }

  /// For Percentage rule to work Context either needs userKey or sessionKey.
  /// If userKey is not provided, sessionKey can be used instead
  /// @param sessionKey
  /// returns [ClientContext]
  ClientContext sessionKey(String sessionKey) {
    _attributes['session'] = [sessionKey];
    return this;
  }

  /// Allows to set Country context when using rollout strategy with Country rule.
  /// @param countryName name of the country provided as enum from [StrategyAttributeCountryName]
  /// returns [ClientContext]
  ClientContext country(StrategyAttributeCountryName countryName) {
    _attributes['country'] = [countryName.name!];
    return this;
  }

  /// Allows to set Device context when using rollout strategy with Device rule.
  /// @param device name of the device provided as enum from [StrategyAttributeDeviceName]
  /// returns [ClientContext]
  ClientContext device(StrategyAttributeDeviceName device) {
    _attributes['device'] = [device.name!];
    return this;
  }

  /// Allows to set Platform context when using rollout strategy with Platform rule.
  /// @param platform name of the platform provided as enum from [StrategyAttributePlatformName]
  /// returns [ClientContext]
  ClientContext platform(StrategyAttributePlatformName platform) {
    _attributes['platform'] = [platform.name!];
    return this;
  }

  /// Allows to set Version context when using rollout strategy with Version rule.
  /// @param version Semantic version
  /// returns [ClientContext]
  ClientContext version(String version) {
    _attributes['version'] = [version];
    return this;
  }

  /// Allows to set Custom context attribute when using rollout strategy with Custom rule.
  /// @param key Name of the Custom rule
  /// @param value Value of the Custom rule
  /// returns [ClientContext]
  ClientContext attr(String key, String value) {
    _attributes[key] = [value];
    return this;
  }

  /// Allows to set a Custom context attribute with a list of values when using rollout strategy with Custom rule.
  /// @param key Name of the Custom rule
  /// @param values Values of the Custom rule
  /// returns [ClientContext]
  ClientContext attrs(String key, List<String> values) {
    _attributes[key] = values;
    return this;
  }

  /// Call this method to clear Context
  ClientContext clear() {
    _attributes.clear();
    return this;
  }

  @override
  Object? getAttr(String key) => _attributes[key];

  /// The attributes, by key (read-only).
  Map<String, List<String>> get attributes => Map.unmodifiable(_attributes);

  @override
  String? defaultPercentageKey() =>
      _attributes['session']?.join(',') ?? _attributes['userkey']?.join(',');

  /// Call this method to rebuild Context
  ///
  /// Throws an [AnotherUserException], and goes back to the context as it was,
  /// if it is for one user ([restrictToOneUser]) and the user key has changed.
  /// If [userKnown] is false, a context with no user key does not say yet who
  /// that user is.
  void build({bool userKnown = true}) {
    if (_oneUser) {
      try {
        checkUser(_userkey, userKnown: userKnown);
      } on AnotherUserException {
        _attributes
          ..clear()
          ..addAll(_accepted);
        rethrow;
      }
      _accepted = Map.of(_attributes);
    }
    final header = generateHeader();
    if (header != _built) _changes++;
    _built = header;
    final build = ++_builds;
    for (var handler in _handlers) {
      handler(header);
      // the handler built another, which every handler has been told of: the
      // rest must not hear of this one after it
      if (build != _builds) return;
    }
  }

  /// The context in FeatureHub's `x-featurehub` header form, or null if
  /// there are no attributes: for each attribute with values,
  /// `encode(key)=encode(values joined by ",")`, sorted, joined with ",".
  /// Keys and values are both encoded as JavaScript's `encodeURIComponent`
  /// does, so a "," or "=" in either cannot be confused with the separators.
  String? generateHeader() {
    final params = [
      for (final MapEntry(:key, :value) in _attributes.entries)
        if (value.isNotEmpty)
          '${Uri.encodeComponent(key)}=${Uri.encodeComponent(value.join(','))}',
    ]..sort();
    return params.isEmpty ? null : params.join(',');
  }

  Future<Function> registerChangeHandler(
    ClientContextChangedHandler handler,
  ) async {
    _handlers.add(
      handler,
    ); // have to do this first in case other code triggers before this callback

    try {
      await handler(generateHeader());
      return () => {_handlers.remove(handler)};
    } catch (e) {
      _handlers.remove(handler);
      return () => {};
    }
  }
}
