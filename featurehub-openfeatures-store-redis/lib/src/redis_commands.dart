import 'dart:async';

import 'package:redis/redis.dart';

/// The Redis operations [RedisFeatureStore] uses.
abstract interface class RedisCommands {
  Future<String?> get(String key);

  /// `MGET`: the values of [keys], in order, all read at the same moment.
  Future<List<String?>> getAll(List<String> keys);

  Future<void> set(String key, String value);

  /// `WATCH key`: a following [setAll] fails if [key] changes first.
  Future<void> watch(String key);

  Future<void> unwatch();

  /// Sets [values] in one transaction (`MULTI`, `SET`..., `EXEC`). Returns
  /// false if a watched key changed, in which case nothing was set.
  Future<bool> setAll(Map<String, String> values);

  /// Releases the connection. A store that is attached again after closing
  /// uses its commands again, so they should then open another (as
  /// [ReconnectingRedisCommands] do).
  Future<void> close();
}

/// An error that the Redis server answered with, or the `redis` package gave.
///
/// It has no more of the server's error than its code, such as `ERR` or
/// `WRONGPASS`: the rest can repeat the command, a password included.
class RedisCommandException implements Exception {
  /// The error's code, or null if it has none.
  final String? code;

  RedisCommandException._(String? message)
    : code = _code.firstMatch(message ?? '')?[1];

  static final _code = RegExp(r'^-?([A-Z][A-Z0-9]*)(?:\s|$)');

  @override
  String toString() => 'Redis error${code == null ? '' : ' $code'}';
}

/// Runs [command], whose errors are then safe to log.
Future<T> _safely<T>(Future<T> Function() command) async {
  try {
    return await command();
  } on RedisError catch (e, s) {
    Error.throwWithStackTrace(RedisCommandException._(e.error), s);
  } on RedisRuntimeError catch (_, s) {
    Error.throwWithStackTrace(RedisCommandException._(null), s);
  }
}

/// [RedisCommands] over a connection from the `redis` package.
///
/// The connection must be used by one operation at a time;
/// [RedisFeatureStore] serialises its operations.
class PackageRedisCommands implements RedisCommands {
  final Command _command;
  final RedisConnection? _connection;

  PackageRedisCommands(this._command, [this._connection]);

  /// Connects to Redis at [host]:[port] (over TLS if [secure]), then
  /// authenticates with [password] (and [username], for Redis ACLs) and
  /// selects [database] if given.
  static Future<PackageRedisCommands> connect({
    String host = 'localhost',
    int port = 6379,
    bool secure = false,
    String? username,
    String? password,
    int? database,
  }) async {
    final connection = RedisConnection();
    final command = secure
        ? await connection.connectSecure(host, port)
        : await connection.connect(host, port);
    try {
      if (password != null) {
        await _safely(() => command.send_object(['AUTH', ?username, password]));
      }
      if (database != null) {
        await _safely(() => command.send_object(['SELECT', '$database']));
      }
    } catch (e) {
      await connection.close();
      rethrow;
    }
    return PackageRedisCommands(command, connection);
  }

  @override
  Future<String?> get(String key) async {
    final value = await _safely(() => _command.get(key));
    return value == null ? null : '$value';
  }

  @override
  Future<List<String?>> getAll(List<String> keys) async {
    final values =
        await _safely(() => _command.send_object(['MGET', ...keys])) as List;
    return [for (final value in values) value == null ? null : '$value'];
  }

  @override
  Future<void> set(String key, String value) =>
      _safely(() => _command.set(key, value));

  @override
  Future<void> watch(String key) =>
      _safely(() => _command.send_object(['WATCH', key]));

  @override
  Future<void> unwatch() => _safely(() => _command.send_object(['UNWATCH']));

  @override
  Future<bool> setAll(Map<String, String> values) async {
    final transaction = await _safely(_command.multi);
    for (final e in values.entries) {
      // these complete with EXEC; a failed EXEC never completes them
      transaction.set(e.key, e.value).ignore();
    }
    try {
      await _safely(transaction.exec);
      return true;
    } on TransactionError {
      return false;
    }
  }

  @override
  Future<void> close() async => _connection?.close();
}

/// [RedisCommands] over a connection opened when it is first needed, and
/// opened again after one fails (the `redis` package's own connections never
/// recover).
///
/// A command that fails, or takes longer than [timeout], throws, and drops
/// the connection; the next opens another. So a transaction whose
/// connection fails part way always fails: it is never completed on another
/// connection, where nothing is watched.
class ReconnectingRedisCommands implements RedisCommands {
  final Future<RedisCommands> Function() _open;

  /// How long to wait to connect, or for a command.
  final Duration timeout;

  RedisCommands? _connection;

  /// How many times this has been closed: a connection being opened
  /// meanwhile is not kept.
  int _closes = 0;

  /// Opens connections with [_open]; [connected] is one already open.
  ReconnectingRedisCommands(
    this._open, {
    RedisCommands? connected,
    this.timeout = const Duration(seconds: 5),
  }) : _connection = connected;

  Future<RedisCommands> _connect() async {
    final open = _connection;
    if (open != null) return open;
    final closes = _closes;
    final opening = _open();
    final RedisCommands opened;
    try {
      opened = await opening.timeout(timeout);
    } on TimeoutException {
      // one that opens after all is not used
      opening.then((late) => late.close()).ignore();
      rethrow;
    }
    if (closes != _closes) {
      opened.close().ignore();
      throw StateError('The Redis connection is closed');
    }
    return _connection = opened;
  }

  Future<T> _run<T>(Future<T> Function(RedisCommands redis) command) async {
    final connection = await _connect();
    try {
      return await command(connection).timeout(timeout);
    } catch (_) {
      if (identical(_connection, connection)) _connection = null;
      connection.close().ignore();
      rethrow;
    }
  }

  @override
  Future<String?> get(String key) => _run((redis) => redis.get(key));

  @override
  Future<List<String?>> getAll(List<String> keys) =>
      _run((redis) => redis.getAll(keys));

  @override
  Future<void> set(String key, String value) =>
      _run((redis) => redis.set(key, value));

  @override
  Future<void> watch(String key) => _run((redis) => redis.watch(key));

  @override
  Future<void> unwatch() async {
    // a new connection watches nothing
    if (_connection != null) await _run((redis) => redis.unwatch());
  }

  @override
  Future<bool> setAll(Map<String, String> values) =>
      _run((redis) => redis.setAll(values));

  /// Closes the connection. A later command opens another.
  @override
  Future<void> close() async {
    _closes++;
    final connection = _connection;
    _connection = null;
    await connection?.close();
  }
}
