import 'package:featurehub_client_api/api.dart';

import 'js_compat.dart';
import 'netmask.dart';
import 'semver.dart';

/// Matches one supplied context value against a strategy attribute.
///
/// [match] judges ONE element of what the context supplied; NOT_EQUALS and
/// EXCLUDES are that element's own. ApplyFeature drops the elements that do
/// not [converts] convert, and needs every remaining element to match
/// NOT_EQUALS and EXCLUDES, any one for the other conditionals
/// (rollout-strategies.yaml algorithm.attributes_match).
abstract interface class StrategyMatcher {
  bool match(Object suppliedValue, FeatureRolloutStrategyAttribute attr);

  /// False if [suppliedValue] does not convert to this matcher's type (not a
  /// number, version, date-time, boolean or IPv4 address or block), so it is
  /// dropped as if the context had not supplied it. [match] is still false
  /// for such a value.
  bool converts(Object suppliedValue);
}

/// Finds the [StrategyMatcher] for a strategy attribute's field type.
abstract interface class MatcherRepository {
  StrategyMatcher findMatcher(FeatureRolloutStrategyAttribute attr);
}

typedef _Cond = RolloutStrategyAttributeConditional;

List<String> _stringValues(List<dynamic> values) =>
    values.where((v) => v != null).map((v) => jsToString(v as Object)).toList();

bool _regexMatch(String value, String pattern) {
  try {
    return RegExp(pattern).hasMatch(value);
  } on FormatException {
    return false;
  }
}

/// BOOLEAN (rollout-strategies.yaml matchers.BOOLEAN): a boolean, or `true`
/// / `false` in any case. Anything else is not a boolean: a supplied one is
/// dropped, values are ignored.
class BooleanMatcher implements StrategyMatcher {
  const BooleanMatcher();

  static bool? _toBool(Object? v) {
    if (v is bool) return v;
    if (v is! String) return null;
    return switch (v.toLowerCase()) {
      'true' => true,
      'false' => false,
      _ => null,
    };
  }

  @override
  bool converts(Object suppliedValue) => _toBool(suppliedValue) != null;

  @override
  bool match(Object suppliedValue, FeatureRolloutStrategyAttribute attr) {
    // only the first value that is a boolean is relevant
    final values = attr.values.map(_toBool).nonNulls.toList();

    if (values.isEmpty) return false;

    final val = _toBool(suppliedValue);
    if (val == null) return false;

    // only the first value is relevant
    if (attr.conditional == _Cond.EQUALS) return val == values[0];
    if (attr.conditional == _Cond.NOT_EQUALS) return val != values[0];

    return false;
  }
}

class StringMatcher implements StrategyMatcher {
  const StringMatcher();

  /// every value is a string
  @override
  bool converts(Object suppliedValue) => true;

  @override
  bool match(Object suppliedValue, FeatureRolloutStrategyAttribute attr) =>
      matchString(jsToString(suppliedValue), attr);

  bool matchString(String suppliedValue, FeatureRolloutStrategyAttribute attr) {
    final vals = attrToStringValues(attr);

    switch (attr.conditional) {
      case _Cond.EQUALS:
        return vals.contains(suppliedValue);
      case _Cond.ENDS_WITH:
        return vals.any((v) => suppliedValue.endsWith(v));
      case _Cond.STARTS_WITH:
        return vals.any((v) => suppliedValue.startsWith(v));
      case _Cond.GREATER:
        return vals.any((v) => suppliedValue.compareTo(v) > 0);
      case _Cond.GREATER_EQUALS:
        return vals.any((v) => suppliedValue.compareTo(v) >= 0);
      case _Cond.LESS:
        return vals.any((v) => suppliedValue.compareTo(v) < 0);
      case _Cond.LESS_EQUALS:
        return vals.any((v) => suppliedValue.compareTo(v) <= 0);
      case _Cond.NOT_EQUALS:
        return !vals.contains(suppliedValue);
      case _Cond.INCLUDES:
        return vals.any((v) => suppliedValue.contains(v));
      case _Cond.EXCLUDES:
        return !vals.any((v) => suppliedValue.contains(v));
      case _Cond.REGEX:
        return vals.any((v) => _regexMatch(suppliedValue, v));
    }
  }

  /// overridden by the date matchers
  List<String> attrToStringValues(FeatureRolloutStrategyAttribute attr) =>
      _stringValues(attr.values);
}

/// The only date-time strings accepted (rollout-strategies.yaml
/// matchers.iso_date_time), matched case-insensitively after trimming.
final _isoDateTimePattern = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})'
  r'(?:T(\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?(?:Z|([+-])(\d{2}):?(\d{2}))?)?$',
  caseSensitive: false,
);

/// A date or date-time as an instant in UTC: a [DateTime] as it is, or a
/// string that is ISO-8601 in the accepted form. A date alone is midnight
/// UTC, and a date-time without an offset is UTC, never local time. Null for
/// anything else (a number, `15/06/2020`, `2020-06-15 10:00:00`), and for one
/// that is not real: `2020-02-30`, `24:00` or an offset of `+99:99` is never
/// rolled over to another date.
DateTime? parseIsoDateTime(Object value) {
  if (value is DateTime) return value.toUtc();
  if (value is! String) return null;
  final parts = _isoDateTimePattern.firstMatch(value.trim());
  if (parts == null) return null;
  int part(int group) => int.parse(parts.group(group) ?? '0');

  final (month, day) = (part(2), part(3));
  final (hour, minute, second) = (part(4), part(5), part(6));
  final (offsetHours, offsetMinutes) = (part(9), part(10));
  if (hour > 23 || minute > 59 || second > 59) return null;
  if (offsetHours > 23 || offsetMinutes > 59) return null;
  // digits after the sixth are below a microsecond
  final fraction = (parts.group(7) ?? '').padRight(6, '0').substring(0, 6);
  final local = DateTime.utc(
    part(1),
    month,
    day,
    hour,
    minute,
    second,
    0,
    int.parse(fraction),
  );
  // a month or day that does not exist has been rolled over
  if (local.month != month || local.day != day) return null;
  final offset = Duration(hours: offsetHours, minutes: offsetMinutes);
  return parts.group(8) == '-' ? local.add(offset) : local.subtract(offset);
}

/// [utc] truncated to the whole second.
DateTime truncateToSecond(DateTime utc) =>
    utc.subtract(Duration(microseconds: utc.microsecondsSinceEpoch % 1000000));

String _isoDate(DateTime utc) => utc.toIso8601String().substring(0, 10);

/// [utc] as `YYYY-MM-DDTHH:MM:SSZ` (fractions of a second dropped).
String isoDateTimeToSecond(DateTime utc) =>
    '${utc.toUtc().toIso8601String().substring(0, 19)}Z';

class DateMatcher extends StringMatcher {
  const DateMatcher();

  @override
  bool converts(Object suppliedValue) =>
      parseIsoDateTime(suppliedValue) != null;

  @override
  bool match(Object suppliedValue, FeatureRolloutStrategyAttribute attr) {
    final parsed = parseIsoDateTime(suppliedValue);
    if (parsed == null) return false;
    return matchString(_isoDate(parsed), attr);
  }

  @override
  List<String> attrToStringValues(FeatureRolloutStrategyAttribute attr) => attr
      .values
      .where((v) => v != null)
      .map((v) => v is DateTime ? _isoDate(v.toUtc()) : jsToString(v as Object))
      .toList();
}

class DateTimeMatcher extends StringMatcher {
  const DateTimeMatcher();

  @override
  bool converts(Object suppliedValue) =>
      parseIsoDateTime(suppliedValue) != null;

  @override
  bool match(Object suppliedValue, FeatureRolloutStrategyAttribute attr) {
    final parsed = parseIsoDateTime(suppliedValue);
    if (parsed == null) return false;
    return matchString(isoDateTimeToSecond(parsed), attr);
  }

  /// Each value that is an ISO-8601 date or date-time is normalised as the
  /// supplied value is (UTC, to the second); any other is used as it is.
  @override
  List<String> attrToStringValues(FeatureRolloutStrategyAttribute attr) =>
      attr.values.where((v) => v != null).map((v) {
        final parsed = parseIsoDateTime(v as Object);
        return parsed != null ? isoDateTimeToSecond(parsed) : jsToString(v);
      }).toList();
}

class NumberMatcher implements StrategyMatcher {
  const NumberMatcher();

  @override
  bool converts(Object suppliedValue) => strictNumber(suppliedValue) != null;

  @override
  bool match(Object comparedValue, FeatureRolloutStrategyAttribute attr) {
    // a supplied value that is not a number never matches, whatever the
    // conditional; values that are not numbers are ignored. Numbers compare
    // as doubles (2.50 equals 2.5)
    final suppliedValue = strictNumber(comparedValue)?.toDouble();
    if (suppliedValue == null) return false;

    final nums = [
      for (final v in attr.values)
        if (strictNumber(v) case final n?) n.toDouble(),
    ];

    switch (attr.conditional) {
      case _Cond.EQUALS:
        return nums.any((v) => v == suppliedValue);
      case _Cond.GREATER:
        return nums.any((v) => suppliedValue > v);
      case _Cond.GREATER_EQUALS:
        return nums.any((v) => suppliedValue >= v);
      case _Cond.LESS:
        return nums.any((v) => suppliedValue < v);
      case _Cond.LESS_EQUALS:
        return nums.any((v) => suppliedValue <= v);
      case _Cond.NOT_EQUALS:
        return !nums.any((v) => suppliedValue == v);
      // string conditionals have no meaning for a number
      case _Cond.INCLUDES:
      case _Cond.EXCLUDES:
      case _Cond.REGEX:
      case _Cond.ENDS_WITH:
      case _Cond.STARTS_WITH:
        return false;
    }
  }
}

/// SEMANTIC_VERSION: SemVer 2.0.0 versions compared by precedence, and
/// node-semver ranges for INCLUDES / EXCLUDES (rollout-strategies.yaml 2.0.0
/// matchers.SEMANTIC_VERSION).
class SemanticVersionMatcher implements StrategyMatcher {
  const SemanticVersionMatcher();

  @override
  bool converts(Object suppliedValue) =>
      SemVer.tryParse(jsToString(suppliedValue)) != null;

  @override
  bool match(Object comparedValue, FeatureRolloutStrategyAttribute attr) {
    // a supplied value that is not a version never matches, whatever the
    // conditional
    final supplied = SemVer.tryParse(jsToString(comparedValue));
    if (supplied == null) return false;

    final vals = _stringValues(attr.values);

    // values that are not versions (or ranges) are ignored
    Iterable<SemVer> versions() => vals.map(SemVer.tryParse).nonNulls;
    Iterable<SemVerRange> ranges() => vals.map(SemVerRange.tryParse).nonNulls;

    switch (attr.conditional) {
      case _Cond.EQUALS:
        return versions().any((v) => supplied.compareTo(v) == 0);
      case _Cond.NOT_EQUALS:
        return !versions().any((v) => supplied.compareTo(v) == 0);
      case _Cond.GREATER:
        return versions().any((v) => supplied.compareTo(v) > 0);
      case _Cond.GREATER_EQUALS:
        return versions().any((v) => supplied.compareTo(v) >= 0);
      case _Cond.LESS:
        return versions().any((v) => supplied.compareTo(v) < 0);
      case _Cond.LESS_EQUALS:
        return versions().any((v) => supplied.compareTo(v) <= 0);
      case _Cond.INCLUDES:
        return ranges().any((r) => r.test(supplied));
      case _Cond.EXCLUDES:
        return !ranges().any((r) => r.test(supplied));
      case _Cond.ENDS_WITH:
      case _Cond.STARTS_WITH:
      case _Cond.REGEX:
        return false;
    }
  }
}

class IPNetworkMatcher implements StrategyMatcher {
  const IPNetworkMatcher();

  /// an IPv4 address or block; an IPv6 or invalid one is dropped
  @override
  bool converts(Object suppliedValue) {
    try {
      Netmask(jsToString(suppliedValue));
      return true;
    } on FormatException {
      return false;
    }
  }

  /// Whether [block] contains [ip]: not if either is invalid, so an invalid
  /// block does not stop the others matching.
  static bool _contains(String block, String ip) {
    try {
      return Netmask(block).contains(ip);
    } on FormatException {
      return false;
    }
  }

  @override
  bool match(Object comparedValue, FeatureRolloutStrategyAttribute attr) {
    final vals = _stringValues(attr.values);
    final ip = jsToString(comparedValue);

    // an invalid address or network never matches
    try {
      switch (attr.conditional) {
        case _Cond.EQUALS:
        case _Cond.INCLUDES:
          return vals.any((v) => _contains(v, ip));
        case _Cond.NOT_EQUALS:
        case _Cond.EXCLUDES:
          return !vals.any((v) => Netmask(v).contains(ip));
        default:
          return false;
      }
    } on FormatException {
      return false;
    }
  }
}

class MatcherRegistry implements MatcherRepository {
  const MatcherRegistry();

  @override
  StrategyMatcher findMatcher(FeatureRolloutStrategyAttribute attr) {
    switch (attr.type) {
      case RolloutStrategyFieldType.STRING:
        return const StringMatcher();
      case RolloutStrategyFieldType.SEMANTIC_VERSION:
        return const SemanticVersionMatcher();
      case RolloutStrategyFieldType.NUMBER:
        return const NumberMatcher();
      case RolloutStrategyFieldType.DATE:
        return const DateMatcher();
      case RolloutStrategyFieldType.DATETIME:
        return const DateTimeMatcher();
      case RolloutStrategyFieldType.BOOLEAN:
        return const BooleanMatcher();
      case RolloutStrategyFieldType.IP_ADDRESS:
        return const IPNetworkMatcher();
    }
  }
}
