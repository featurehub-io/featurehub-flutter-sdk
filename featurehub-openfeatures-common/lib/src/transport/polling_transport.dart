import 'dart:async';

import 'package:logging/logging.dart';

import '../repository.dart';
import 'featurehub_transport.dart';
import 'polling_limits.dart';
import 'safe_text.dart';

final _log = Logger('featurehub_polling');

/// The scheduling shared by the polling transports
/// ([FeatureHubPollingTransport] polling FeatureHub, and
/// [FeatureSnapshotTransport] polling your own server). A subclass makes the
/// requests ([fetch]); this decides when.
///
/// - [FeatureHubUpdateMode.activePolling]: after each poll finishes,
///   successful or not, the next is made the full [currentInterval] (the
///   poll interval, or a pollInterval from FeatureHub that replaced
///   it) later, measured from the end of the poll: a slow or failing server
///   is never polled faster than that, and a failure never becomes a tight
///   retry loop.
/// - [FeatureHubUpdateMode.passivePolling]: no polls of its own; a request is
///   made when [refreshIfStale] is called (as flags are read) and the
///   features are older than the interval. After a failure, no request is
///   made until the interval has passed.
///
/// Requests are made one at a time; a context change forces one at once.
///
/// An [interval] of zero polls once: the first request is made, and no other
/// (in either mode, whatever a FeatureHub pollInterval says) except those a
/// context change forces. Any other interval must be at least 5 seconds.
abstract class PollingTransport implements FeatureHubTransport {
  final ClientFeatureRepository repository;

  /// The configured poll interval.
  final Duration interval;

  /// True for [FeatureHubUpdateMode.activePolling], false for passive.
  final bool active;

  bool _closed = false;
  Timer? _timer;
  Future<void>? _inFlight;

  /// Passive polling, after a failed request: no unforced request before this,
  /// so an outage does not cost a request per evaluation.
  DateTime? _retryAfter;

  /// Whether the first request has been made (an interval of zero then
  /// makes no more).
  bool _requested = false;

  bool _lastFailed = false;

  /// How many are waiting for features (see [askingAgain]).
  int _waiting = 0;
  Timer? _again;

  /// Waits for [features]. Meanwhile, with passive polling, a request that
  /// failed is made again once [currentInterval] has passed: nothing else asks, as a
  /// flag that is read may be what is waiting.
  Future<T> askingAgain<T>(Future<T> features) {
    _waiting++;
    _askAgain();
    return features.whenComplete(() {
      if (--_waiting > 0) return;
      _again?.cancel();
      _again = null;
    });
  }

  void _askAgain() {
    final after = _retryAfter;
    if (_waiting == 0 || after == null || _again != null) return;
    if (active || _once || _closed || isDead) return;
    final wait = after.difference(DateTime.now());
    _again = Timer(wait.isNegative ? Duration.zero : wait, () async {
      _again = null;
      await _request();
      _askAgain();
    });
  }

  /// True if the last request failed and no other is being made: a context
  /// whose request it was is only asked for again when the application asks
  /// (or by the next poll, if there is one).
  bool get lastRequestFailed => _lastFailed && _wanted == 0;

  /// How many requests are being made, or must be. A flag being read is not
  /// counted unless it makes one: most of the time it does not need to.
  int _wanted = 0;

  /// Completes when no request is being made or waiting to be.
  Future<void> get idle async {
    while (_inFlight != null) {
      await _inFlight;
    }
  }

  /// Throws an [ArgumentError] for a negative [interval], or one between zero
  /// and 5 seconds.
  PollingTransport(this.repository, this.interval, {required this.active}) {
    validatePollInterval(interval);
  }

  /// True if the interval is zero: poll once.
  bool get _once => interval == Duration.zero;

  /// Makes one request, unless (when not [force]d) the features are still
  /// fresh. Throws for errors worth retrying; a permanent rejection is
  /// notified as a failure and makes [isDead] true.
  Future<void> fetch({bool force = false});

  /// How many requests [fetch] has sent: counted as each is sent (one not
  /// needed, as the features are fresh, is not counted).
  int get requestsMade;

  /// True once the source has stopped for good (rejected, or stale).
  bool get isDead;

  /// The wait between polls, or after a failed one: [interval], or what the source asked
  /// for instead (FeatureHub's pollInterval).
  Duration get currentInterval;

  /// With [shared], a request made since this was asked for (while it waited
  /// its turn) does instead, even if it failed.
  Future<void> _request({bool force = false, bool shared = false}) {
    final asked = requestsMade;
    if (force) _wanted++;
    // one request at a time; a forced request waits for the current one
    final previous = _inFlight ?? Future<void>.value();
    final next = previous.then((_) async {
      if (force) _wanted--;
      // closed: no more requests, whatever asks (a context change, a read)
      if (_closed) return;
      if (shared && requestsMade != asked) return;
      final retryAfter = _retryAfter;
      if (!force && retryAfter != null && DateTime.now().isBefore(retryAfter)) {
        return;
      }
      // poll once: after the first request, only forced ones
      if (!force && _once && _requested) return;
      _requested = true;
      _wanted++;
      try {
        // (after a failure the features are wanted, however fresh those of
        // the context before are)
        await fetch(force: force || _lastFailed);
        _lastFailed = false;
        _retryAfter = null;
      } catch (e) {
        _log.fine('Fetching features failed: ${safeError(e)}');
        _lastFailed = true;
        if (!active && !_once) {
          _retryAfter = DateTime.now().add(currentInterval);
          _askAgain();
        }
      } finally {
        _wanted--;
      }
    });
    _inFlight = next;
    return next.whenComplete(() {
      if (identical(_inFlight, next)) _inFlight = null;
    });
  }

  @override
  Future<void> start() async {
    if (repository.readyness == Readyness.Ready) {
      // already ready (e.g. from a store's features): fetch in the background
      unawaited(_request(shared: true).then((_) => _scheduleNext()));
    } else {
      await _request(shared: true);
      _scheduleNext();
    }
  }

  void _scheduleNext() {
    if (!active || _once || _closed || isDead) return;
    // the full interval (or the pollInterval that replaced it), from the end of
    // the poll just made
    _timer = Timer(currentInterval, () async {
      _timer = null;
      await _request(force: true);
      _scheduleNext();
    });
  }

  // a request sends the context as it is when it is made, so one made since
  // this change is for this context or a later one: quick changes share it
  @override
  Future<void> contextChanged() => _request(force: true, shared: true);

  @override
  Future<void> refreshIfStale() => active ? Future.value() : _request();

  @override
  Future<void> close() async {
    _closed = true;
    _again?.cancel();
    _again = null;
    _timer?.cancel();
    _timer = null;
  }
}
