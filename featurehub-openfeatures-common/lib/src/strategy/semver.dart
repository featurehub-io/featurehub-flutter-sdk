// SemVer 2.0.0 versions and node-semver 7 ranges, for the SEMANTIC_VERSION
// matcher (rollout-strategies.yaml 2.0.0 matchers.SEMANTIC_VERSION).
//
// The range parsing is a port of node-semver 7's Range and Comparator with
// their default options (not loose, includePrerelease false): the same
// regular expressions and the same rewriting steps, so that a range means
// here exactly what it means to node-semver.

/// The largest integer node-semver accepts in a version
/// (Number.MAX_SAFE_INTEGER).
final _maxSafeInteger = BigInt.from(9007199254740991);
const _maxLength = 256;

/// A SemVer 2.0.0 version, ordered by its precedence ([compareTo]); build
/// metadata is kept out of it.
class SemVer implements Comparable<SemVer> {
  final BigInt major;
  final BigInt minor;
  final BigInt patch;
  final List<String> prerelease;

  SemVer._(this.major, this.minor, this.patch, this.prerelease);

  bool get isPrerelease => prerelease.isNotEmpty;

  /// `major.minor.patch[-prerelease]`, as node-semver's `version`.
  String get version =>
      '$major.$minor.$patch${prerelease.isEmpty ? '' : '-${prerelease.join('.')}'}';

  /// node-semver's `new SemVer(text)` (not loose): a full
  /// `[v]MAJOR.MINOR.PATCH[-PRERELEASE][+BUILD]`, surrounding whitespace
  /// trimmed. Null if it is not one.
  static SemVer? _strict(String text) {
    if (text.length > _maxLength) return null;
    final m = _full.firstMatch(text.trim());
    if (m == null) return null;
    final parts = [m.group(1)!, m.group(2)!, m.group(3)!].map(BigInt.parse);
    if (parts.any((p) => p > _maxSafeInteger)) return null;
    final [major, minor, patch] = parts.toList();
    final pre = m.group(4);
    return SemVer._(
      major,
      minor,
      patch,
      pre == null ? const [] : pre.split('.'),
    );
  }

  /// A version as rollout-strategies.yaml defines it: SemVer 2.0.0 with an
  /// optional leading `v`, where a missing minor or patch is 0 (`2` and
  /// `2.0` are 2.0.0). Null for anything else (`1.2.3.4`, `01.2.3`,
  /// ` 1.2.3`, `1.2.x`).
  static SemVer? tryParse(String text) {
    final m = _version.firstMatch(text);
    if (m == null) return null;
    return _strict(
      '${m.group(1)}.${m.group(2) ?? 0}.${m.group(3) ?? 0}'
      '${m.group(4) ?? ''}${m.group(5) ?? ''}',
    );
  }

  @override
  int compareTo(SemVer other) {
    var c = major.compareTo(other.major);
    if (c != 0) return c.sign;
    c = minor.compareTo(other.minor);
    if (c != 0) return c.sign;
    c = patch.compareTo(other.patch);
    if (c != 0) return c.sign;
    // a pre-release is lower than its release
    if (isPrerelease && !other.isPrerelease) return -1;
    if (!isPrerelease && other.isPrerelease) return 1;
    for (var i = 0; ; i++) {
      final a = i < prerelease.length ? prerelease[i] : null;
      final b = i < other.prerelease.length ? other.prerelease[i] : null;
      if (a == null && b == null) return 0;
      if (b == null) return 1;
      if (a == null) return -1;
      final c = _compareIdentifiers(a, b);
      if (c != 0) return c;
    }
  }

  static final _numeric = RegExp(r'^[0-9]+$');

  static int _compareIdentifiers(String a, String b) {
    final aNum = _numeric.hasMatch(a);
    final bNum = _numeric.hasMatch(b);
    if (aNum && bNum) return BigInt.parse(a).compareTo(BigInt.parse(b)).sign;
    if (aNum) return -1;
    if (bNum) return 1;
    return a == b ? 0 : (a.compareTo(b) < 0 ? -1 : 1);
  }

  @override
  bool operator ==(Object other) => other is SemVer && compareTo(other) == 0;

  @override
  int get hashCode => Object.hash(major, minor, patch, prerelease.join('.'));

  @override
  String toString() => version;
}

/// rollout-strategies.yaml matchers.SEMANTIC_VERSION.version.grammar
final _version = RegExp(
  r'^v?(0|[1-9]\d*)(?:\.(0|[1-9]\d*)(?:\.(0|[1-9]\d*)(-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)?)?$',
);

// ---- node-semver 7's regular expressions (internal/re.js), strict forms

const _numericIdentifier = r'0|[1-9]\d*';
const _numericIdentifierLoose = r'\d+';
const _nonNumericIdentifier = r'\d*[a-zA-Z-][a-zA-Z0-9-]*';
const _mainVersion =
    '($_numericIdentifier)\\.($_numericIdentifier)\\.($_numericIdentifier)';
const _mainVersionLoose =
    '($_numericIdentifierLoose)\\.($_numericIdentifierLoose)\\.($_numericIdentifierLoose)';
const _prereleaseIdentifier = '(?:$_nonNumericIdentifier|$_numericIdentifier)';
const _prereleaseIdentifierLoose =
    '(?:$_nonNumericIdentifier|$_numericIdentifierLoose)';
const _prerelease =
    '(?:-($_prereleaseIdentifier(?:\\.$_prereleaseIdentifier)*))';
const _prereleaseLoose =
    '(?:-?($_prereleaseIdentifierLoose(?:\\.$_prereleaseIdentifierLoose)*))';
const _buildIdentifier = '[a-zA-Z0-9-]+';
const _build = '(?:\\+($_buildIdentifier(?:\\.$_buildIdentifier)*))';
const _fullPlain = 'v?$_mainVersion$_prerelease?$_build?';
const _loosePlain = '[v=\\s]*$_mainVersionLoose$_prereleaseLoose?$_build?';
const _gtlt = '((?:<|>)?=?)';
const _xRangeIdentifier = '$_numericIdentifier|x|X|\\*';
const _xRangePlain =
    '[v=\\s]*($_xRangeIdentifier)'
    '(?:\\.($_xRangeIdentifier)'
    '(?:\\.($_xRangeIdentifier)'
    '(?:$_prerelease)?$_build?'
    ')?)?';

final _full = RegExp('^$_fullPlain\$');
final _buildRe = RegExp(_build);
final _xRange = RegExp('^$_gtlt\\s*$_xRangePlain\$');
final _tildeTrim = RegExp(r'(\s*)(?:~>?)\s+');
final _tilde = RegExp('^(?:~>?)$_xRangePlain\$');
final _caretTrim = RegExp(r'(\s*)(?:\^)\s+');
final _caret = RegExp('^(?:\\^)$_xRangePlain\$');
final _comparator = RegExp('^$_gtlt\\s*($_fullPlain)\$|^\$');
final _comparatorTrim = RegExp('(\\s*)$_gtlt\\s*($_loosePlain|$_xRangePlain)');
final _hyphenRange = RegExp(
  '^\\s*($_xRangePlain)\\s+-\\s+($_xRangePlain)\\s*\$',
);
final _star = RegExp(r'(<|>)?=?\s*\*');
final _gte0 = RegExp(r'^\s*>=\s*0\.0\.0\s*$');
final _whitespace = RegExp(r'\s+');

bool _isX(String? id) =>
    id == null || id.isEmpty || id.toLowerCase() == 'x' || id == '*';

String _inc(Object n) => (BigInt.parse('$n') + BigInt.one).toString();

/// One comparator of a range: an operator and a version, or any version.
class _Comparator {
  final String operator;
  final SemVer? semver; // null: any version

  _Comparator._(this.operator, this.semver);

  /// Throws [FormatException] if [comp] is not a comparator.
  factory _Comparator(String comp) {
    final m = _comparator.firstMatch(comp.trim().split(_whitespace).join(' '));
    if (m == null) throw FormatException('Invalid comparator: $comp');
    var op = m.group(1) ?? '';
    if (op == '=') op = '';
    final text = m.group(2);
    if (text == null || text.isEmpty) return _Comparator._(op, null);
    final v = SemVer._strict(text);
    if (v == null) throw FormatException('Invalid version: $text');
    return _Comparator._(op, v);
  }

  String get value => semver == null ? '' : '$operator${semver!.version}';

  bool get isNullSet => value == '<0.0.0-0';

  bool test(SemVer version) {
    final s = semver;
    if (s == null) return true;
    final c = version.compareTo(s);
    return switch (operator) {
      '' => c == 0,
      '>' => c > 0,
      '>=' => c >= 0,
      '<' => c < 0,
      '<=' => c <= 0,
      _ => false,
    };
  }
}

/// A node-semver 7 range (default options): comparators joined by spaces
/// (AND) and `||` (OR), with hyphen ranges, x-ranges, tilde and caret.
class SemVerRange {
  final List<List<_Comparator>> _set;

  SemVerRange._(this._set);

  /// The range [range] means, or null if node-semver would reject it.
  static SemVerRange? tryParse(String range) {
    try {
      return SemVerRange._parse(range);
    } on FormatException {
      return null;
    }
  }

  factory SemVerRange._parse(String range) {
    final raw = range.trim().replaceAll(_whitespace, ' ');
    var set = raw
        .split('||')
        .map((r) => _parseRange(r.trim()))
        .where((c) => c.isNotEmpty)
        .toList();
    if (set.isEmpty) throw FormatException('Invalid SemVer Range: $raw');

    if (set.length > 1) {
      final first = set.first;
      set = set.where((c) => !c.first.isNullSet).toList();
      if (set.isEmpty) {
        set = [first];
      } else if (set.length > 1) {
        for (final c in set) {
          if (c.length == 1 && c.first.semver == null) {
            set = [c];
            break;
          }
        }
      }
    }
    return SemVerRange._(set);
  }

  /// True if [version] satisfies the range: all the comparators of any
  /// one of its sets, where a pre-release version must also be named, as a
  /// pre-release of the same major.minor.patch, by a comparator in that set.
  bool test(SemVer version) => _set.any((s) => _testSet(s, version));

  static bool _testSet(List<_Comparator> set, SemVer version) {
    if (!set.every((c) => c.test(version))) return false;
    if (!version.isPrerelease) return true;
    for (final c in set) {
      final allowed = c.semver;
      if (allowed == null || !allowed.isPrerelease) continue;
      if (allowed.major == version.major &&
          allowed.minor == version.minor &&
          allowed.patch == version.patch) {
        return true;
      }
    }
    return false;
  }

  static List<_Comparator> _parseRange(String input) {
    var range = input.replaceFirstMapped(_hyphenRange, _hyphenReplace);
    range = range.replaceAllMapped(
      _comparatorTrim,
      (m) => '${m[1]}${m[2]}${m[3]}',
    );
    range = range.replaceAllMapped(_tildeTrim, (m) => '${m[1]}~');
    range = range.replaceAllMapped(_caretTrim, (m) => '${m[1]}^');

    final rangeList = range
        .split(' ')
        .map(_parseComparator)
        .join(' ')
        .split(_whitespace)
        .map((c) => c.trim().replaceFirst(_gte0, ''));

    final rangeMap = <String, _Comparator>{};
    for (final text in rangeList) {
      final comp = _Comparator(text);
      if (comp.isNullSet) return [comp];
      rangeMap[comp.value] = comp;
    }
    if (rangeMap.length > 1) rangeMap.remove('');
    return rangeMap.values.toList();
  }

  static String _parseComparator(String comp) {
    comp = comp.replaceFirst(_buildRe, '');
    comp = _eachWord(comp.trim(), _replaceCaret);
    comp = _eachWord(comp.trim(), _replaceTilde);
    comp = _eachWord(comp, (c) => _replaceXRange(c.trim()));
    return comp.trim().replaceFirst(_star, '');
  }

  static String _eachWord(String comp, String Function(String) f) =>
      comp.split(_whitespace).map(f).join(' ');

  static String _replaceTilde(String comp) =>
      comp.replaceFirstMapped(_tilde, (m) {
        final [maj, min, pat, pr] = [m[1], m[2], m[3], m[4]];
        if (_isX(maj)) return '';
        if (_isX(min)) return '>=$maj.0.0 <${_inc(maj!)}.0.0-0';
        if (_isX(pat)) return '>=$maj.$min.0 <$maj.${_inc(min!)}.0-0';
        if (pr != null && pr.isNotEmpty) {
          return '>=$maj.$min.$pat-$pr <$maj.${_inc(min!)}.0-0';
        }
        return '>=$maj.$min.$pat <$maj.${_inc(min!)}.0-0';
      });

  static String _replaceCaret(String comp) =>
      comp.replaceFirstMapped(_caret, (m) {
        final [maj, min, pat, pr] = [m[1], m[2], m[3], m[4]];
        if (_isX(maj)) return '';
        if (_isX(min)) return '>=$maj.0.0 <${_inc(maj!)}.0.0-0';
        if (_isX(pat)) {
          return maj == '0'
              ? '>=$maj.$min.0 <$maj.${_inc(min!)}.0-0'
              : '>=$maj.$min.0 <${_inc(maj!)}.0.0-0';
        }
        final from = pr != null && pr.isNotEmpty
            ? '>=$maj.$min.$pat-$pr'
            : '>=$maj.$min.$pat';
        if (maj == '0') {
          return min == '0'
              ? '$from <$maj.$min.${_inc(pat!)}-0'
              : '$from <$maj.${_inc(min!)}.0-0';
        }
        return '$from <${_inc(maj!)}.0.0-0';
      });

  static String _replaceXRange(String comp) =>
      comp.replaceFirstMapped(_xRange, (m) {
        var gtlt = m[1] ?? '';
        Object? maj = m[2], min = m[3], pat = m[4];
        final xM = _isX(maj as String?);
        final xm = xM || _isX(min as String?);
        final xp = xm || _isX(pat as String?);
        final anyX = xp;

        if (gtlt == '=' && anyX) gtlt = '';
        // includePrerelease is false
        var pr = '';

        if (xM) {
          return gtlt == '>' || gtlt == '<' ? '<0.0.0-0' : '*';
        } else if (gtlt.isNotEmpty && anyX) {
          if (xm) min = 0;
          pat = 0;
          if (gtlt == '>') {
            gtlt = '>=';
            if (xm) {
              maj = _inc(maj!);
              min = 0;
              pat = 0;
            } else {
              min = _inc(min!);
              pat = 0;
            }
          } else if (gtlt == '<=') {
            gtlt = '<';
            if (xm) {
              maj = _inc(maj!);
            } else {
              min = _inc(min!);
            }
          }
          if (gtlt == '<') pr = '-0';
          return '$gtlt$maj.$min.$pat$pr';
        } else if (xm) {
          return '>=$maj.0.0$pr <${_inc(maj!)}.0.0-0';
        } else if (xp) {
          return '>=$maj.$min.0$pr <$maj.${_inc(min!)}.0-0';
        }
        return m[0]!;
      });

  // `1.2.3 - 2.3.4` => `>=1.2.3 <=2.3.4`
  static String _hyphenReplace(Match m) {
    var from = m[1] ?? '';
    final [fM, fm, fp, fpr] = [m[2], m[3], m[4], m[5]];
    var to = m[7] ?? '';
    final [tM, tm, tp, tpr] = [m[8], m[9], m[10], m[11]];

    if (_isX(fM)) {
      from = '';
    } else if (_isX(fm)) {
      from = '>=$fM.0.0';
    } else if (_isX(fp)) {
      from = '>=$fM.$fm.0';
    } else {
      from = '>=$from';
    }

    if (_isX(tM)) {
      to = '';
    } else if (_isX(tm)) {
      to = '<${_inc(tM!)}.0.0-0';
    } else if (_isX(tp)) {
      to = '<$tM.${_inc(tm!)}.0-0';
    } else if (tpr != null && tpr.isNotEmpty) {
      to = '<=$tM.$tm.$tp-$tpr';
    } else {
      to = '<=$to';
    }
    return '$from $to'.trim();
  }
}
