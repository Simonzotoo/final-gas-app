/// How fresh the detector's latest reading is.
///
/// The detector pushes a reading every few seconds while it is online, so a
/// reading older than [staleAfter] means the detector is off or offline and
/// the screen is showing the last known state, not the live one.
class ReadingAge {
  static const staleAfter = Duration(minutes: 2);

  /// Parses the detector's `DateTime` field ("2026-12-14 09:19:08", device
  /// local time). Returns null when missing, malformed, or before the
  /// detector's clock was synced (1970).
  static DateTime? parse(Object? value) {
    if (value is! String) return null;
    final t = DateTime.tryParse(value.trim().replaceFirst(' ', 'T'));
    if (t == null || t.year < 2000) return null;
    return t;
  }

  static Duration age(DateTime readingAt, [DateTime? now]) {
    final d = (now ?? DateTime.now()).difference(readingAt);
    return d.isNegative ? Duration.zero : d; // tolerate small clock skew
  }

  static bool isStale(DateTime? readingAt, [DateTime? now]) =>
      readingAt != null && age(readingAt, now) > staleAfter;

  /// Leak readings older than this still show on screen, but no longer pop
  /// up the alert or send a notification on their own. Otherwise everyone
  /// opening the app would be alarmed by a leak that ended long ago while
  /// the detector was off.
  static const alertMaxAge = Duration(hours: 1);

  /// True when a leak reading is too old to raise an alert by itself.
  /// A reading with no usable time still alerts: when unsure, warn.
  static bool tooOldToAlert(DateTime? readingAt, [DateTime? now]) =>
      readingAt != null && age(readingAt, now) > alertMaxAge;

  /// "just now", "4 min ago", "3 h ago", "2 days ago".
  static String describe(DateTime readingAt, [DateTime? now]) {
    final d = age(readingAt, now);
    if (d.inSeconds < 60) return 'just now';
    if (d.inMinutes < 60) return '${d.inMinutes} min ago';
    if (d.inHours < 48) return '${d.inHours} h ago';
    return '${d.inDays} days ago';
  }
}
